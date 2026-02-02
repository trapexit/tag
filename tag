#!/usr/bin/env python3
# http://musicbrainz.org/doc/MusicBrainz_Picard/Tags/Mapping

import argparse
import math
import os
import re
import shutil
import stat
import string
import sys
from collections import defaultdict

import mutagen


DEBUG = False
ALLOWEDEXTS = ['.ogg','.flac']
IMPORTANTTAGS = ['date','album','albumartist','artist','title',
                 'tracknumber','remixer','discsubtitle',
                 'discnumber','originalartist','originalalbum',
                 'originaldate','totaltracks','totaldiscs','releasetype','albumversion']
UNIQUETAGS = ['remixer','originalartist','originalalbum',
              'originaldate','tracknumber','title']

# Mapping from category (used in path) to MusicBrainz RELEASETYPE
CATEGORY_TO_RELEASETYPE = {
    'Album': 'album',
    'Single': 'single',
    'EP': 'ep',
    'Demo': 'demo',
    'Live': 'live',
    'Remix': 'remix',
    'Promo': 'album',       # No standard promo type in MusicBrainz
    'Soundtrack': 'soundtrack',
}
REGEXES = {
    'a0' : r'(?P<char>[^/])',
    'a'  : r'(?P<artist>[^/]+?)',
    'aa' : r'(?P<albumartist>[^/]+?)',
    'oa' : r'(?P<originalartist>[^/]+?)',
    'b'  : r'(?P<album>[^/]+?)',
    'ob' : r'(?P<originalalbum>[^/]+?)',
    't'  : r'(?P<title>[^/]+?)',
    'y'  : r'(?P<date>\d\d\d\d)',
    'oy' : r'(?P<originaldate>\d\d\d\d)',
    'd'  : r'(?P<discnumber>\d+)',
    'c'  : r'(?P<category>[^/]+?)',
    'r'  : r'(?P<release>[A-Z])',
    'n'  : r'(?P<tracknumber>\d+)',
    'ds' : r'(?P<discsubtitle>[^/]+?)',
    'e'  : r'(?P<ext>\.[^\.]+?)',
    'rm' : r'(?P<remixer>[^/]+?)',
    'av' : r'(?P<albumversion>[^/]+?)'
    }

def main():
    global DEBUG

    options = parse_args()

    if options['debug']:
        DEBUG = True

    paths = options['paths'] if options['paths'] else [os.getcwd()]

    for path in paths:
        path = os.path.abspath(path)
        if os.path.isfile(path):
            tagfile(options, path)
        elif os.path.isdir(path):
            for root, dirs, files in os.walk(path):
                files.sort()
                for file in files:
                    tagfile(options, os.path.join(root, file))


def parse_args():
    parser = argparse.ArgumentParser(
        description='Audio file tagger - derive and apply tags from filepath conventions',
        epilog='''
alter modifiers (<mod>):
  t                            title capitalization
  c                            capitalize first letter
  l                            lowercase
  u                            uppercase
  s                            swapcase
  a:<str>                      append str to value
  p:<str>                      prepend str to value
  r<sep>oldvalue<sep>newvalue  replace 'oldvalue' with 'newvalue'
                               (<sep> is arbitrary, the char after 'r' is the delimiter)
''',
        formatter_class=argparse.RawDescriptionHelpFormatter
    )

    parser.add_argument('paths', nargs='*', metavar='filepath',
                        help='files or directories to process (default: current directory)')

    parser.add_argument('-e', '--exec', dest='exec', action='store_true',
                        help='execute changes (default is dry run)')
    parser.add_argument('-p', '--print', dest='print', action='store_true',
                        help='print tag information')
    parser.add_argument('-c', '--clear', action='store_true',
                        help='clear existing tags before writing new ones')
    parser.add_argument('-g', '--guess', action='store_true',
                        help='guess tags when not in expected path format')
    parser.add_argument('--copy', metavar='PATH',
                        help='copy files to standard path structure rooted at PATH')
    parser.add_argument('--delete', action='store_true',
                        help='delete source files after copying (use with --copy)')
    parser.add_argument('-s', '--set', action='append', metavar='KEY=VALUE',
                        help='set/overwrite a tag (can be specified multiple times)')
    parser.add_argument('-u', '--unset', action='append', metavar='TAG',
                        help='unset/remove a tag (can be specified multiple times)')
    parser.add_argument('-a', '--alter', action='append', metavar='KEY=<mod>',
                        help='alter a tag value (can be specified multiple times)')
    parser.add_argument('--cleanup-title', action='store_true',
                        help='remove common suffixes from title (e.g., "(Bonus Track)", "(Remastered)")')
    parser.add_argument('--debug', action='store_true',
                        help='enable debug output')

    args = parser.parse_args()

    # Validate --copy path
    if args.copy and (not os.path.exists(args.copy) or not os.path.isdir(args.copy)):
        parser.error(f"copy base path '{args.copy}' doesn't exist or is not a directory")

    # Convert to options dict for compatibility with existing code
    options = {
        'exec': args.exec,
        'print': args.print,
        'clear': args.clear,
        'guess': args.guess,
        'copy': args.copy if args.copy else False,
        'delete': args.delete,
        'cleanup_title': args.cleanup_title,
        'debug': args.debug,
        'set': {},
        'unset': [],
        'alter': defaultdict(list),
        'paths': args.paths
    }

    # Process --set arguments
    if args.set:
        for item in args.set:
            if '=' not in item:
                parser.error(f"--set requires KEY=VALUE format, got: {item}")
            key, value = item.split('=', 1)
            key = key.lower()
            if key in options['set']:
                options['set'][key].append(value)
            else:
                options['set'][key] = [value]

    # Process --unset arguments
    if args.unset:
        for item in args.unset:
            options['unset'].extend(tag.lower() for tag in item.split(','))

    # Process --alter arguments
    if args.alter:
        for item in args.alter:
            if '=' not in item:
                parser.error(f"--alter requires KEY=<mod> format, got: {item}")
            key, value = item.split('=', 1)
            options['alter'][key.lower()].append(value)

    return options

def tagfile(args,filepath):
    dirname  = os.path.dirname(filepath)
    filename,ext = os.path.splitext(filepath)
    if not ext.lower() in ALLOWEDEXTS:
        return

    if args['guess']:
        tags = guesstags(filepath)
    else:
        tags = parsetagsfrompath(filepath)
        if tags:
            tags.update(totals(filepath))

    sanitize_tags(tags)

    if not tags:
        print('ERROR: unable to derive tags for ' + filepath)
        return

    tags.update(args['set'])
    set_releasetype(tags)
    set_albumversion(tags)
    tags.update(padnumerictags(tags))
    tags.update(altertags(args['alter'], tags))
    if args['cleanup_title']:
        cleanup_title(tags)
    for value in args['unset']:
        if value in tags:
            del tags[value]
    if args['print']:
        print('From:', filepath)
    if args['copy']:
        newpath = createfilepathfromtags(args['copy'],tags,ext)
        if not newpath:
            return

        if tags:
            tags.update(totals(filepath))
        tags.update(padnumerictags(tags))
        if args['print']:
            print('To:', newpath)
        if args['exec']:
            try:
                dirname = os.path.dirname(newpath)
                if not os.path.exists(dirname):
                    os.makedirs(dirname)
                if filepath != newpath:
                    if os.access(newpath,os.F_OK):
                        os.remove(newpath)
                    if args['delete']:
                        shutil.move(filepath,newpath)
                    else:
                        shutil.copyfile(filepath,newpath)
                    copy_image(filepath,newpath)
                    filepath = newpath
            except Exception as e:
                if not os.path.exists(newpath):
                    print("Error creating path:", os.path.dirname(newpath))
                else:
                    print("Error:", e)
    try:
        audio = mutagen.File(filepath)
        if audio != None:
            apply_tags(audio,tags,args['clear'])
            if args['print']:
                print_tags(tags)
                print('')

            if args['exec']:
                s = os.stat(filepath)
                os.chmod(filepath, s.st_mode | stat.S_IWUSR)
                add_images_from_dir(audio)
                audio.save()
                os.chmod(filepath, s.st_mode)
    except Exception as e:
        print("Error:", e, filepath)

    return

def apply_tags(audio,tags,clear):
    if audio == None:
        return

    if clear:
        cleartags(audio)
    set_tags(audio,tags)

def print_tags(tags):
    maxlen = max([len(key) for key,value in tags.items()])
    for key,values in sorted(tags.items()):
        for value in values:
            print('%-*s = %s' % (maxlen, key.upper(), value))

def copy_image(oldpath,newpath):
    if not os.path.isdir(oldpath):
        oldpath = os.path.dirname(oldpath)
    if not os.path.isdir(newpath):
        newpath = os.path.dirname(newpath)

    bestfile = None
    files = {file.lower():file for file in os.listdir(oldpath)}
    for name in ['cover','folder','front']:
        for ext in ['.png','.jpg','.jpeg','.gif']:
            if name+ext in files:
                bestfile = files[name+ext]

    if bestfile == None:
        for lfile,file in files.items():
            filename,ext = os.path.splitext(file)
            ext = ext.lower()
            if ext in ['.png','.jpg','.jpeg','.gif']:
                bestfile = file
                break

    if bestfile:
        filename,ext = os.path.splitext(bestfile)
        source = os.path.join(oldpath,bestfile)
        target = os.path.join(newpath,'cover'+ext.lower())
        try:
            shutil.copyfile(source,target)
        except:
            pass
        return target

    return None

def add_images_from_dir(audio):
    if type(audio) != mutagen.flac.FLAC:
        return

    filepath = os.path.abspath(audio.filename)
    dirname  = os.path.dirname(filepath)

    files = os.listdir(dirname)
    for ext in ['.png','.jpeg','.jpg','.gif']:
        if 'cover'+ext in files:
            imagepath = os.path.join(dirname,'cover'+ext)
            add_image(audio,imagepath)
            return

def add_image(audio,imagepath):
    image = mutagen.flac.Picture()
    with open(imagepath,'rb') as f:
        image.data = f.read()
        audio.add_picture(image)
        f.close()

def cleartags(audio):
    sf = None
    if 'source_format' in audio:
        sf = audio['source_format']
    elif 'sourceformat' in audio:
        sf = audio['sourceformat']
    audio.clear()
    if sf:
        audio['sourceformat'] = sf

def set_tags(audio,tags):
    if 'source_format' in audio:
        tags['sourceformat'] = audio['source_format']
    elif 'sourceformat' in audio:
        tags['sourceformat'] = audio['sourceformat']

    for tag in ['char', 'release', 'ext']:
        if tag in tags:
            del tags[tag]

    for key, value in tags.items():
        audio[key] = value

def padnumerictags(tags):
    if 'tracknumber' in tags:
        if 'totaltracks' in tags:
            tags['tracknumber'] = [padnumber(tags['tracknumber'][0], tags['totaltracks'][0], 2)]
        else:
            tags['tracknumber'] = [padnumber(tags['tracknumber'][0], minpadding=2)]

    if 'totaltracks' in tags:
        tags['totaltracks'] = [padnumber(tags['totaltracks'][0], minpadding=2)]

#    if tags.has_key('discnumber'):
#        if tags.has_key('totaldiscs'):
#            tags['discnumber'] = [padnumber(tags['discnumber'][0],
#                                            tags['totaldiscs'][0])]
#        else:
#            tags['discnumber'] = [padnumber(tags['discnumber'][0])]

#    if tags.has_key('totaldiscs'):
#        tags['totaldiscs'] = [padnumber(tags['totaldiscs'][0])]

    return tags

def parsetagsfromdirpath(path):
    FILEPATH=os.path.abspath(path)
    if os.path.isfile(FILEPATH):
        PATH=os.path.dirname(FILEPATH)+os.sep;
    elif os.path.isdir(FILEPATH):
        PATH+=os.sep
    elif not os.path.splitext(FILEPATH)[1]:
        PATH=FILEPATH
    elif os.path.splitext(FILEPATH)[1]:
        PATH=os.path.dirname(FILEPATH)+os.sep

    T = string.Template

    PATTERNS = [
        r'/${a0}/${aa}/${c}/${y}${r}=${b}_\[${ds}\]_\{${oy}\}_<${av}>/',
        r'/${a0}/${aa}/${c}/${y}${r}=${b}_\{${oy}\}_<${av}>/',
        r'/${a0}/${aa}/${c}/${y}${r}=${b}_\[${ds}\]_<${av}>/',
        r'/${a0}/${aa}/${c}/${y}${r}=${b}_<${av}>/',
        r'/${a0}/${aa}/${c}/${b}_\[${ds}\]_\{${oy}\}_<${av}>/',
        r'/${a0}/${aa}/${c}/${b}_\{${oy}\}_<${av}>/',
        r'/${a0}/${aa}/${c}/${b}_\[${ds}\]_<${av}>/',
        r'/${a0}/${aa}/${c}/${b}_<${av}>/',
        r'/${a0}/${aa}/${c}/${y}${r}=${b}_\[${ds}\]_\{${oy}\}/',
        r'/${a0}/${aa}/${c}/${y}${r}=${b}_\{${oy}\}/',
        r'/${a0}/${aa}/${c}/${y}${r}=${b}_\[${ds}\]/',
        r'/${a0}/${aa}/${c}/${y}${r}=${b}/',
        r'/${a0}/${aa}/${c}/${b}_\[${ds}\]_\{${oy}\}/',
        r'/${a0}/${aa}/${c}/${b}_\{${oy}\}/',
        r'/${a0}/${aa}/${c}/${b}_\[${ds}\]/',
        r'/${a0}/${aa}/${c}/${b}/']

    TAGS = {}
    for pattern in PATTERNS:
        reg = T(pattern).substitute(REGEXES)
        m = regex_search(reg,PATH)
        if m:
            TAGS.update(m.groupdict())
            break

    if TAGS:
        for key, value in TAGS.items():
            TAGS[key] = [value.replace('_', ' ')]

    return TAGS

def parsetagsfromfilename(filename):
    global DEBUG
    FILEPATH = os.path.abspath(filename)
    FILENAME = os.path.basename(FILEPATH)

    T = string.Template

    FILENAMEPATTERNS = [
        r'${t}_\[${a}\]_\{${oa}\|${oy}\|${ob}\}${e}',
        r'${t}_\[${a}\]_\{${oa}\|${oy}\}${e}',
        r'${t}_\[${a}\]_\{${oa}\|${ob}\}${e}',
        r'${t}_\[${a}\]_\{${oa}\}${e}',
        r'${t}_\[${a}\]_\<${rm}\>${e}',
        r'${t}_\[${a}\]${e}',
        r'${t}_\{${oa}\|${oy}\|${ob}\}${e}',
        r'${t}_\{${oa}\|${oy}\}${e}',
        r'${t}_\{${oa}\|${ob}\}${e}',
        r'${t}_\{${oy}\}${e}',
        r'${t}_\{${oa}\}${e}',
        r'${t}_\{${oa}\|${oy}\|${ob}\}_\<${rm}\>${e}',
        r'${t}_\{${oa}\|${oy}\}_\<${rm}\>${e}',
        r'${t}_\{${oa}\|${ob}\}_\<${rm}\>${e}',
        r'${t}_\{${oy}\}_\<${rm}\>${e}',
        r'${t}_\{${oa}\}_\<${rm}\>${e}',
        r'${t}_\<${rm}\>${e}',
        r'${t}${e}']

    TAGS = {}
    for pattern in FILENAMEPATTERNS:
        reg = T(r'${d}.${n}=' + pattern).substitute(REGEXES)
        m = regex_match('^' + reg + '$', FILENAME)
        if m:
            if DEBUG:
                print("Pattern matched:", pattern)
            TAGS = m.groupdict()
            break

    for pattern in FILENAMEPATTERNS:
        reg = T(r'${n}=' + pattern).substitute(REGEXES)
        m = regex_match('^' + reg + '$', FILENAME)
        if m:
            if DEBUG:
                print("Pattern matched:", pattern)
            TAGS = m.groupdict()
            break

    if not TAGS:
        for pattern in FILENAMEPATTERNS:
            reg = T(pattern).substitute(REGEXES)
            m = regex_match('^' + reg + '$', FILENAME)
            if m:
                if DEBUG:
                    print("Pattern matched:", pattern)
                TAGS = m.groupdict()
                break

    if TAGS:
        if 'ext' in TAGS:
            del TAGS['ext']

        for key, value in TAGS.items():
            TAGS[key] = [value.replace('_', ' ')]

    return TAGS

def parsetagsfrompath(filepath):
    dirtags  = parsetagsfromdirpath(filepath)
    filetags = parsetagsfromfilename(filepath)

    if ('artist' not in filetags and
        'albumartist' in dirtags):
        filetags['artist'] = dirtags['albumartist']

    tags = dirtags;
    tags.update(filetags)

    return tags

def totals(filepath):
    tags = {}
    tags['totaltracks'] = [str(totaltracks(filepath))]
    count = totaldiscs(filepath)
    if count:
        tags['totaldiscs'] = [str(totaldiscs(filepath))]
    return tags

def totaltracks(filepath):
    dirname = os.path.dirname(filepath)
    files = os.listdir(dirname)
    max = 0
    count = 0
    for file in files:
        filename,ext = os.path.splitext(file)
        if ext.lower() in ALLOWEDEXTS:
            count += 1
            match = regex_match(r"^(\d+)=.*$", file)
            if match:
                match = int(match.groups()[0])
                if match > max:
                    max = match
    if max:
        return max
    return count

def totaldiscs(filepath):
    dirname = os.path.dirname(filepath)
    files = os.listdir(dirname)
    max = 0
    for file in files:
        match = regex_search(r"(^|\D+)(\d)\d\d\D+", file)
        if match:
            match = int(match.groups()[1])
            if match > max:
                max = match
    return max

def padnumber(num, maxnum = 100, minpadding = None):
    if int(maxnum) <= 0:
        maxnum = 1
    padding = math.log(float(maxnum),10)
    if padding < minpadding:
        padding = minpadding

    return str(int(num)).zfill(int(padding))

def guess_tracknumber(filename):
    nums = regex_findall(r'\d+', filename)
    values = {}
    for num in nums:
        values[len(num)] = num

    if 2 in values:
        return str(values[2])
    if 3 in values:
        return str(values[3][1:])
    if 1 in values:
        return str(values[1])
    return None

def guess_tracknumber_totaltracks(tags,filepath):
    filepath     = os.path.abspath(filepath)
    dirname      = os.path.dirname(filepath)
    filename     = os.path.basename(filepath)
    filename,ext = os.path.splitext(filename)

    if ('tracknumber' not in tags or
        int(tags['tracknumber'][0].split('/')[0]) == 0 or
        not tags['tracknumber'][0]):
        tracknumber = guess_tracknumber(filename)
        if tracknumber:
            tags['tracknumber'] = [tracknumber]

    if 'tracknumber' in tags:
        split = tags['tracknumber'][0].split('/')
        if len(split) == 2:
            tags['tracknumber'] = [str(split[0])]
            if 'totaltracks' not in tags:
                tags['totaltracks'] = [str(split[1])]
            else:
                total = totaltracks(filepath)
                tags['totaltracks'] = [str(total)]

    if ('tracknumber' in tags and not
        tags['tracknumber'][0].isdigit()):
        files = os.listdir(dirname)
        files.sort()
        total       = 0
        tracknumber = 0
        for file in files:
            tmpfilename,tmpext = os.path.splitext(file)
            if tmpext == ext:
                total += 1
                if tmpfilename == filename:
                    tracknumber = total
        tags['tracknumber'] = [str(tracknumber)]
        tags['totaltracks'] = [str(total)]

def guess_discnumber_totaldiscs(tags, filepath):
    if ('totaldiscs' not in tags and
        'discnumber' in tags):
        split = tags['discnumber'][0].split('/')
        if len(split) == 2:
            tags['discnumber'] = [str(split[0])]
            tags['totaldiscs'] = [str(split[1])]

    if 'discnumber' not in tags:
        match = regex_search(r'[cC][dD](\d)', filepath)
        if match:
            tags['discnumber'] = [str(match.group(1))]

    if 'discnumber' not in tags:
        filename = os.path.basename(filepath)
        match = regex_search(r"(^|\D+)(\d)\d\d\D+", filename)
        if match:
            tags['discnumber'] = [str(match.group(1))]

    if ('totaldiscs' in tags and
        int(tags['totaldiscs'][0]) == 1):
        del tags['totaldiscs']
        del tags['discnumber']

def guess_albumartist_artist_album(tags, filepath):
    if ('albumartist' in tags and
        'artist' not in tags):
        tags['artist'] = tags['albumartist']
    elif ('artist' in tags and
          'albumartist' not in tags):
        tags['albumartist'] = tags['artist']

    if ('artist' not in tags or
        'album' not in tags):
        dirname = os.path.dirname(filepath)
        ext = os.path.splitext(filepath)[1].lower()
        files = os.listdir(dirname)
        files = [os.path.splitext(file)[0]
                 for file in files
                 if os.path.splitext(file)[1].lower() == ext]
        lcs = LongestCommonSubstring(files)
        if not lcs:
            lcs = os.path.basename(dirname)

        split = clean_filename(lcs)
        if 'artist' not in tags and split:
            tags['artist'] = [split.pop(0)]
        if 'album' not in tags and split:
            tags['album'] = [split.pop(0)]

    if ('artist' in tags and
        'albumartist' not in tags):
        tags['albumartist'] = tags['artist']

def guess_title(tags, filepath):
    if 'title' in tags:
        return

    filename     = os.path.basename(filepath)
    filename,ext = os.path.splitext(filename)

    title = filename

    if 'albumartist' in tags:
        lst = [title, tags['albumartist'][0]]
        lcs = LongestCommonSubstring(lst)
        title = title.replace(lcs, '')
    if 'artist' in tags:
        lst = [title, tags['artist'][0]]
        lcs = LongestCommonSubstring(lst)
        title = title.replace(lcs, '')

    if 'tracknumber' in tags:
        tn = tags['tracknumber'][0]
        rv = regex_search('.*?' + tn + '(.*)', filename)
        if rv:
            title = rv.group(1)

    tags['title'] = [title.strip(' _-')]

def guess_category(tags, filepath):
    if 'category' in tags:
        return

    if 'album' in tags:
        category = scrape_category(tags['album'][0])
    else:
        dirname = os.path.dirname(filepath)
        category = scrape_category(dirname)

    tags['category'] = [category]

def guess_date(tags, filepath):
    tryfilepath = True
    if 'date' in tags:
        rv = regex_search(r'(\d\d\d\d)', tags['date'][0])
        if rv:
            tags['date'] = [rv.group(1).strip()]
            tryfilepath = False

    if tryfilepath:
        rv = regex_search(r'(\d\d\d\d)', filepath)
        if rv:
            tags['date'] = [rv.group(1).strip()]

def guesstags(filepath):
    tags = {}

    filepath = os.path.abspath(filepath)
    dirname = os.path.dirname(filepath)
    filename = os.path.basename(filepath)
    filename,ext = os.path.splitext(filename)

    files = os.listdir(dirname)
    files.remove(filename+ext)
    files = [os.path.join(dirname,file) for file in files]

    tags = scrapetagsfrom(files)
    for tag in UNIQUETAGS:
        if tag in tags:
            del tags[tag]
    tags.update(scrapetagsfrom([filepath]))

    pathtags = parsetagsfromdirpath(filepath)
    tags.update(pathtags)

    guess_tracknumber_totaltracks(tags,filepath)
    guess_discnumber_totaldiscs(tags,filepath)
    guess_albumartist_artist_album(tags,filepath)
    guess_title(tags,filepath)
    guess_category(tags,filepath)
    guess_date(tags,filepath)

    return tags;

def scrapetagsfrom(files):
    tags = {}
    for filepath in files:
        filename,ext = os.path.splitext(filepath)
        if not ext.lower() in ALLOWEDEXTS:
            continue
        try:
            audio = mutagen.File(filepath)
            if not audio:
                continue
            for tag in IMPORTANTTAGS:
                if (tag not in tags and
                    tag in audio and
                    audio[tag][0].strip()):
                    tags[tag] = audio[tag]
        except:
            pass
    return tags

def createfilepathfromtags(base,tags,ext):
    KEYS = ['albumartist','album','title']
    for KEY in KEYS:
        if KEY not in tags:
            print("Error with renaming: necessary tag " + KEY.upper() + " not present")
            return None

    albumartist = tags['albumartist'][0]
    split = albumartist.split()
    if split[0].lower() in ['a','the']:
        char = split[1][0]
    else:
        char = split[0][0]

    if 'category' in tags:
        category = tags['category'][0]
    else:
        category = scrape_category(tags)

    album = tags['album'][0]
    if 'date' in tags:
        date = tags['date'][0]
        if 'release' in tags:
            release = tags['release'][0]
        else:
            path = os.path.join(base,char,albumartist,category)
            release = findnextrelease(path,date,album)
        album = date + release + '=' + album
    else:
        album = tags['album'][0]

    if 'discsubtitle' in tags:
        album += '_[' + tags['discsubtitle'][0] + ']'

    if ('originaldate' in tags and
        'originalartist' not in tags and
        'originalalbum' not in tags):
        album += '_{' + tags['originaldate'][0] + '}'

    filename = tags['title'][0]
    if 'tracknumber' in tags:
        filename = tags['tracknumber'][0] + '=' + filename
        if 'discnumber' in tags:
            filename = tags['discnumber'][0] + '.' + filename

    if ('artist' in tags and
        albumartist != tags['artist'][0]):
        filename += '_[' + tags['artist'][0] + ']'

    if 'originalartist' in tags:
        filename += '_{' + tags['originalartist'][0]
        if 'originaldate' in tags:
            filename += '|' + tags['originaldate'][0]
        if 'originalalbum' in tags:
            filename += '|' + tags['originalalbum'][0]
        filename += '}'

    if 'remixer' in tags:
        filename += '_<' + tags['remixer'][0] + '>'

    filename += ext

    albumartist = regex_sub(r'[_ ]*/[_ ]*',r'_-_',albumartist)
    category    = regex_sub(r'[_ ]*/[_ ]*',r'_-_',category)
    album       = regex_sub(r'[_ ]*/[_ ]*',r'_-_',album)
    filename    = regex_sub(r'[_ ]*/[_ ]*',r'_-_',filename)

    path = os.path.join(base,char,albumartist,category,album,filename)

    path = path.replace(' ', '_')

    return path

def checkfilepathfromtags(filepath, tags):
    newtags = parsetagsfrompath(filepath)
    for tag in newtags:
        if tag not in tags:
            print(newtags, "\n", tags)
            sys.exit(0)
        elif newtags[tag] != tags[tag]:
            print(filepath)
            print(newtags, "\n", tags)
            sys.exit(0)

def findnextrelease(path, year, album):
    return 'A'
    if os.path.exists(path) and os.path.isdir(path):
        pattern = '^' + year + '([A-Z])'
        pattern2 = pattern + '=' + album.replace(' ', '_')
        rv = 'A'
        files = os.listdir(path)
        for file in files:
            match = regex_match(pattern2, file)
            if match:
                return match.groups()[0]
            match = regex_match(pattern, file)
            if match:
                match = match.groups()[0]
                if match > rv:
                    rv = match
        return chr(ord(rv) + 1)
    else:
        return 'A'

def clean_filename(filename):
    filename = re.sub(r'[^\w\s\'\,\.\!\?]+', '|', filename)
    filename = re.sub(r'\s*\|\s*', '|', filename)
    filename = re.sub(r'\|+', '|', filename)
    return [v for v in filename.split('|') if v]

def scrape_category(string):
    album = string.lower()
    if regex_search(r'[\s(]*single[)\s]*', album):
        return 'Single'
    elif regex_search(r'[\s(]*ep[)\s]*', album):
        return 'EP'
    elif regex_search(r'[\s(]*demo[)\s]*', album):
        return 'Demo'
    elif regex_search(r'[\s(]*live[)\s]*', album):
        return 'Live'
    elif regex_search(r'[\s(]*remix[)\s]*', album):
        return 'Remix'
    elif regex_search(r'[\s(]*promo[)\s]*', album):
        return 'Promo'
    elif regex_search(r'[\s(]*ost[)\s]*', album):
        return 'Soundtrack'
    elif regex_search(r'[\s(]*soundtrack[)\s]*', album):
        return 'Soundtrack'
    else:
        return 'Album'

# Patterns for title cleanup - matches common suffixes to remove
# Case-insensitive patterns that match parenthesized or bracketed suffixes
TITLE_CLEANUP_PATTERNS = [
    r'\s*[\(\[]\s*bonus(\s+track)?\s*[\)\]]',
    r'\s*[\(\[]\s*deluxe(\s+edition)?(\s+bonus)?(\s+track)?\s*[\)\]]',
    r'\s*[\(\[]\s*remaster(ed)?\s*[\)\]]',
    r'\s*[\(\[]\s*\d{4}\s+remaster(ed)?\s*[\)\]]',
    r'\s*[\(\[]\s*re-?recorded\s*[\)\]]',
    r'\s*[\(\[]\s*remix(ed)?\s*[\)\]]',
    r'\s*[\(\[]\s*live\s*[\)\]]',
    r'\s*[\(\[]\s*live\s+\d{4}\s*[\)\]]',
    r'\s*[\(\[]\s*acoustic(\s+version)?\s*[\)\]]',
    r'\s*[\(\[]\s*demo(\s+version)?\s*[\)\]]',
    r'\s*[\(\[]\s*alternate(\s+version)?\s*[\)\]]',
    r'\s*[\(\[]\s*alt\.?\s+version\s*[\)\]]',
    r'\s*[\(\[]\s*edit(ed)?\s*[\)\]]',
    r'\s*[\(\[]\s*radio\s+edit\s*[\)\]]',
    r'\s*[\(\[]\s*single\s+version\s*[\)\]]',
    r'\s*[\(\[]\s*album\s+version\s*[\)\]]',
    r'\s*[\(\[]\s*extended(\s+version)?\s*[\)\]]',
    r'\s*[\(\[]\s*instrumental\s*[\)\]]',
    r'\s*[\(\[]\s*explicit\s*[\)\]]',
    r'\s*[\(\[]\s*clean(\s+version)?\s*[\)\]]',
    r'\s*[\(\[]\s*mono\s*[\)\]]',
    r'\s*[\(\[]\s*stereo\s*[\)\]]',
    r'\s*[\(\[]\s*previously\s+unreleased\s*[\)\]]',
    r'\s*[\(\[]\s*unreleased\s*[\)\]]',
]

def cleanup_title(tags):
    """Remove common suffixes like (Bonus Track), (Remastered), etc. from title."""
    if 'title' not in tags:
        return

    for i, title in enumerate(tags['title']):
        original = title
        for pattern in TITLE_CLEANUP_PATTERNS:
            title = re.sub(pattern, '', title, flags=re.IGNORECASE)
        # Strip any trailing whitespace left over
        title = title.rstrip()
        tags['title'][i] = title

def altertags(alters, tags):
    newtags = {}
    for key, ops in alters.items():
        if key in tags:
            newtags[key] = []
            for tagvalue in tags[key]:
                for op in ops:
                    if op == 't':
                        tagvalue = tagvalue.title()
                    elif op == 'c':
                        tagvalue = tagvalue.capitalize()
                    elif op == 'l':
                        tagvalue = tagvalue.lower()
                    elif op == 'u':
                        tagvalue = tagvalue.upper()
                    elif op == 's':
                        tagvalue = tagvalue.swapcase()
                    elif op[0] == 'r':
                        split = op.split(op[1])
                        if len(split) == 3:
                            tagvalue = tagvalue.replace(split[1],split[2])
                    elif op[0] == 'a' and op[1] == ':':
                        tagvalue = tagvalue + op[2:]
                    elif op[0] == 'p' and op[1] == ':':
                        tagvalue = op[2:] + tagvalue
                newtags[key].append(tagvalue)
    return newtags

def sanitize_tags(tags):
    if 'date' in tags:
        rv = regex_search(r'(\d\d\d\d)', tags['date'][0])
        if rv:
            tags['date'] = [rv.group(0).strip()]

    if 'tracknumber' in tags:
        split = tags['tracknumber'][0].split('/')
        if len(split) >= 2:
            tags['tracknumber'] = [str(split[0])]
            if 'totaltracks' not in tags:
                tags['totaltracks'] = [str(split[1])]

def set_releasetype(tags):
    """Set RELEASETYPE tag based on category, if not already set."""
    if 'releasetype' in tags:
        return  # Already set (e.g., via --set), don't override
    if 'category' in tags:
        category = tags['category'][0]
        releasetype = CATEGORY_TO_RELEASETYPE.get(category, 'album')
        tags['releasetype'] = [releasetype]

def set_albumversion(tags):
    """Set ALBUMVERSION tag from albumversion if present in tags."""
    if 'albumversion' in tags:
        # Already parsed from path, just ensure it's a list
        if not isinstance(tags['albumversion'], list):
            tags['albumversion'] = [tags['albumversion']]

def regex_sub(frompattern,topattern,string):
    return re.sub(frompattern,topattern,string,flags=re.UNICODE)

def regex_search(pattern,string):
    return re.search(pattern,string,re.UNICODE)

def regex_match(pattern,string):
    return re.match(pattern,string,re.UNICODE)

def regex_findall(pattern,string):
    return re.findall(pattern,string,re.UNICODE)

def LongestCommonSubstring(S1, S2 = None):
    if type(S1) == type([]) and S2 == None:
        lcs = S1[0]
        for element in S1:
            lcs = LongestCommonSubstring(element,lcs)
        return lcs

    M = [[0]*(1+len(S2)) for i in range(1+len(S1))]
    longest, x_longest = 0, 0
    for x in range(1, 1+len(S1)):
        for y in range(1, 1+len(S2)):
            if S1[x-1] == S2[y-1]:
                M[x][y] = M[x-1][y-1] + 1
                if M[x][y]>longest:
                    longest = M[x][y]
                    x_longest  = x
            else:
                M[x][y] = 0
    return S1[x_longest-longest: x_longest]

if __name__ == "__main__":
    main()
