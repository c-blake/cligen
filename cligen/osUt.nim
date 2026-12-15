## This module is a grab bag of utility code that is often useful interfacing
## between CLIs and the OS.  Example:
##
## .. code-block:: nim
##  proc something*(file="", delim='\n', paths: seq[string]): int =
##    ## Do example on paths which are the UNION of ``paths`` & optional
##    ## ``delim``-delimited input ``file`` (stdin if "-"|if "" & stdin not
##    ## a tty).  Eg., ``find -type f -print0|example -d\\x00 a b c``.
##    for path in both(fileStrings(file, delim), paths)(): discard
##  dispatch(something)

when not declared(File): import std/syncio
include cligen/unsafeAddr
import std/[os, osproc, strtabs, strutils, dynlib, times, stats, math, hashes]
type csize = uint
type Ce* = CatchableError
when defined(windows):
  import winlean
  proc openOsFhandle*(osh:Handle, mode:cint): cint {.importc: "_open_osfhandle",
                                                     header: "io.h".} # get &
  proc fdClose*(fd: cint): cint {.importc: "_close", header: "io.h".} # free
  #NOTE: Like ANSI C `fclose`, `_close` also closes underlying file.
else: export getAppFilename

proc isatty(f: File): bool =
  when defined(posix):
    proc isatty(fildes: FileHandle): cint {.importc:"isatty",header:"unistd.h".}
  else:
    proc isatty(fildes: FileHandle): cint {.importc:"_isatty",header:"io.h".}
  result = isatty(getFileHandle(f)) != 0'i32

proc ferr*(f: File): cint {.importc: "ferror", header: "stdio.h", tags: [].}
  ## expose ANSI C stdio error condition checking

proc strlen(a: cstring): uint {.header: "string.h".}
proc strerror(n: cint): cstring {.header: "string.h".}
proc perror*(x: cstring, len: int, code: OSErrorCode, err=stderr) =
  ## Clunky w/spartan msgs, but allows safe output from OpenMP || blocks.
  if err == nil: return
  let errStr = strerror(code.cint)
  let errLen = strlen(errStr).int
  try:
    discard err.writeBuffer(x.pointer, len); err.write ": "
    discard err.writeBuffer(errStr, errLen); err.write "\n"
  except CatchableError: discard  # This should perhaps panic

proc perror*(x:cstring, len:int, err=stderr) = perror x, len, osLastError(), err
  ## Clunky w/spartan msgs, but allows safe output from OpenMP || blocks.

proc perror*(x:cstring, err=stderr) = perror x, x.strlen.int, osLastError(), err
  ## Clunky w/spartan msgs, but allows safe output from OpenMP || blocks.

proc useStdin*(path: string): bool =
  ## Decide if ``path`` means stdin ("-" or "" and ``not isatty(stdin)``).
  path in ["-", "/dev/stdin"] or (path.len == 0 and not stdin.isatty)

when not defined(windows) and not defined(cgGetDelim):
  proc c_getdelim*(p: ptr cstring, nA: ptr csize, dlm: cint, f: File): int {.
    importc: "getdelim", header: "stdio.h".}
else: # MS CRT fallback impl; Must declare|define BEFORE Nim decl.
  {.emit: """#include <stdio.h> /* INCLUDESECTION; See `cligen/osUt.nim`. */
#include <stdlib.h> /* SIMD memchr(stdio bufs) is way faster, but MS doesn't..*/
#include <errno.h>  /*..do getdelim since "Most paying customers use C++". :( */
ssize_t cgGetDelim(char **buf, size_t *nBuf, int delim, FILE *fp) {
  char *ptr, *end;      /* pointer pair (ptr < end) framing output data */
  if (!buf || !nBuf || !fp) { errno = EINVAL; return -1; } /* Validate input */
/* 2017 POSIX: "If *n is non-zero, the application shall ensure that *lineptr
     either points to an object of size at least *n bytes, OR IS A NULL POINTER"
implying *nBuf && !*buf CAN use a passed *nBuf.  We instead follow glibc, musl &
FreeBSD which DON'T do that (focusing on a prior lineptr condition in spec?). */
  if (!*nBuf || !*buf){ /* Must both set line size-guess & alloc out buffer. */
    *nBuf = 240;        /* Both 256-16B malloc header size-ish & 3*80 bytes. */
    if (!(*buf = (char *)malloc(*nBuf))) { errno = ENOMEM; return -1; } }
  for (ptr = *buf, end = *buf + *nBuf; /**/; /**/) { /* safe *ptr++ = fgetc() */
    int c = fgetc(fp);                  /* fgetc() */
    if (feof(fp)) {                     /* EOF */
      if (ferror(fp)) return -1;            /* Error return; Bubble up errno */
      if (ptr > *buf) { *ptr = '\0'; return ptr - *buf; } /* Ok return */
      return -1; }                          /* No error, but also no data */
    if (ptr + 2 >= end) {               /* Ensure space (ch|DELIM+NUL) | fail */
      ssize_t offset = ptr - *buf;
      size_t  nBufSz = *nBuf * 2;           /* Grow the output buffer by 2x */
      char   *tmp;                          /* temporary rVal of realloc */
      if (!(tmp = (char *)realloc(*buf, nBufSz))) { errno = ENOMEM; return -1; }
      *buf  = tmp;                          /* Did not fail; Apply edit */
      *nBuf = nBufSz;   /* This&4 lines above would be a nice stdC lib macro */
      ptr = tmp + offset;
      end = tmp + nBufSz; }
    *ptr++ = (char)c;                   /* Add char, inc delims to out buffer */
    if (c == delim) {   /*NOTE: "\0\0" tail wastes 1 byte if delim == '\0' */
      *ptr = '\0';                          /* Terminate & return */
      return ptr - *buf; } } }""".}
  proc c_getdelim*(p: ptr cstring, nA: ptr csize, dlm: cint, f: File): int {.
    importc: "cgGetDelim".} # Thanks to @elijahr for help improving this impl.

proc free(pointr: cstring) {.importc: "free", header: "<stdlib.h>".}
iterator getDelim*(f: File, dlm: char='\n'): string =
  ## Efficient file line/record iterator using POSIX getdelim
  var cline: cstring
  var nAlloc: csize
  var res: string
  while true:
    let length = c_getdelim(cline.addr, nAlloc.addr, cint(dlm), f)
    if length == -1: break
    res.setLen(length - 1)      #-1 => remove dlm char like system.lines()
    if length > 1:
      copyMem(res.cstring, cline, length - 1)
    yield res
  free(cline)

iterator getDelim*(path: string, dlm: char='\n'): string =
  ## Like `getDelim` but take a path instead of an open File.
  let f = open(path)
  for s in f.getDelim(dlm): yield s
  f.close

iterator getDelims*(f: File, dlm: char='\n'): (cstring, int) =
  ## Like `getDelim` but yield `(ptr, len)` not auto-built Nim string.
  ## Note that unlike `lines` or `getDelim`, `len` always *includes* `dlm`.
  ##
  ## .. code-block:: nim
  ##  for (s, n) in stdin.getDelims: # or proc toNimStr(str: cstring, len: int)
  ##    discard toOpenArray[char](cast[ptr UncheckedArray[char]](s), 0, n-1).len
  var s: cstring
  var room: csize
  while (let n = c_getdelim(s.addr, room.addr, cint(dlm), f); n) + 1 > 0:
    yield (s, n)
  s.free

iterator getDelims*(path: string, dlm: char='\n'): (cstring, int) =
  ## Like `getDelims` but take a path instead of an open File.
  let f = if path.len == 0: stdin else: open(path)
  for (s, n) in f.getDelims(dlm): yield (s, n)
  if path.len != 0: f.close

iterator getLenPfx*[T: SomeNumber](f: File): string =
  ## Like `getDelim` but "parse" length-prefixed values where a native-endian
  ## format binary length prefix is `SomeNumber`.  *Caller is responsible for
  ## specifying the right numeric type*, but format is simple & 8-bit clean.
  var s: string
  var len: T
  while f.ureadBuffer(len.addr, len.sizeof) == len.sizeof:
    let n = len.int
    s.setLen n
    if f.ureadBuffer(s[0].addr, n) < n: break
    yield s

proc fileStrings*(path: string, delim: char): auto =
  ## Return an iterator yielding ``delim``-delimited records in file ``path``.
  ## Note ``path = "/"`` is equivalent to a Unix ``path = "/dev/null"``.
  result = iterator(): string =
    if path.useStdin:
      for entry in getDelim(stdin, delim): yield entry
    elif path.len > 0 and path != "/":
      for entry in getDelim(open(path), delim): yield entry

proc both*[T](s: seq[T], it: iterator(): T): iterator(): T =
  ## Return an iterator yielding both seq elements and the passed iterator.
  result = iterator(): T =
    for e in s: yield e
    for e in it(): yield e

proc both*[T](it: iterator(): T, s: seq[T]): iterator(): T =
  ## Return an iterator yielding both seq elements and the passed iterator.
  result = iterator(): T =
    for e in it(): yield e
    for e in s: yield e

when defined(linux) and not defined(android):
  proc putchar*(c: char): cint {.importc: "putchar_unlocked", header: "stdio.h",
                                 discardable.}
else:
  proc putchar*(c: char): cint {.importc, header: "stdio.h", discardable.}

proc uriteBuffer*(f: File, buffer: pointer, len: Natural): int {.inline.} =
  ## Unlocked (i.e. single threaded) libc `writeBuffer` (maybe Linux-only).
  when defined(linux) and not defined(android):
    proc c_fwrite(buf: pointer, size, n: csize, f: File): cint {.
            importc: "fwrite_unlocked", header: "<stdio.h>".}
  else:
    proc c_fwrite(buf: pointer, size, n: csize, f: File): cint {.
            importc: "fwrite", header: "<stdio.h>".}
  result = c_fwrite(buffer, 1, len.csize, f)

proc urite*(f: File, s: string) {.inline.} =
  ## Unlocked (i.e. single threaded) libc `write` (maybe Linux-only).
  if uriteBuffer(f, cstring(s), s.len) != s.len:
    raise newException(IOError, "cannot write string to file")

proc urite*(f: File, a: varargs[string, `$`]) {.inline.} =
  ## Unlocked (i.e. single threaded) libc `write` (maybe Linux-only).
  for x in items(a): urite(f, x)

proc urite*[A,B](f: File, str: string, s: HSlice[A,B]) =
  if s.len < 1: return
  discard f.uriteBuffer(str[s.a].unsafeAddr, s.len)

proc replacingUrite*(f: File, s: string, eor: char, subEor: string) =
  ## Unlocked write `s` to `f` replacing any `eor` char with `subEor`.
  var off = 0
  while true:
    if (let ix = s.find(eor, start=off); ix >= 0):
      discard f.uriteBuffer(s[off].unsafeAddr, ix - off)
      discard f.uriteBuffer(subEor.cstring, subEor.len)
      off = ix + 1
    else:
      discard f.uriteBuffer(s[off].unsafeAddr, s.len - off)
      return

proc cfeof(f: File): cint {.importc: "feof", header: "<stdio.h>".}
proc eof*(f: File): bool {.inline.} = f.cfeof != 0

template outu*(a: varargs[string, `$`]) = stdout.urite(a)
  ## Like `stdout.write` but using fwrite_unlocked

template erru*(a: varargs[string, `$`]) = stderr.urite(a)
  ## Like `stderr.write` but using fwrite_unlocked

proc ureadBuffer*(f: File, buffer: pointer, len: Natural): int {.inline.} =
  when defined(linux) and not defined(android):
    proc c_fread(buf: pointer, size, n: csize, f: File): cint {.
            importc: "fread_unlocked", header: "<stdio.h>".}
  else:
    proc c_fread(buf: pointer, size, n: csize, f: File): cint {.
            importc: "fread", header: "<stdio.h>".}
  result = c_fread(buffer, 1, len.csize, f)

proc simplifyPath*(path: string, collapseDotDot=false): string =
  ##``"././hey///ho/./there/"`` => ``"hey/ho/there/"``.  Result always ends with
  ##``'/'`` as source does (it's an easy client check & setLen to remove it).
  ##If ``collapseDotDot`` then also delete ``foo/.. pairs`` which can alter the
  ##behavior of paths in the presence of symbolic links to directories.
  result = newStringOfCap(path.len)
  if path.startsWith($DirSep): result.add(DirSep)
  for component in path.split(DirSep):
    if component == "" or component == ".": continue  #nix empty & identity
    if collapseDotDot and component == ".." and result.len > 0:
      result.setLen(result.len - 1)                   #maybe nix foo/.. pairs
      continue
    result.add(component)
    result.add(DirSep)
  if result.len > 0:
    if not path.endsWith($DirSep):
      result.setLen(result.len - 1)
  else:
    result = "." & (if path.endsWith($DirSep): $DirSep else: "")

proc loadSym*(x: string): pointer =
  ## split ``x`` on ``':'`` into library:symbol parts, ``dynlib.loadLib`` the
  ## library and then ``dynlib.symAddr`` the symbol.  Returns the pointer or nil
  ## if either operation fails.
  let cols = x.split(':')
  if cols.len != 2:
    stderr.write("\"" & x & "\" not of form <lib.so>:<func>\n"); return
  let lib = loadLib(cols[0])
  if lib == nil:
    stderr.write("could not loadLib \"" & cols[0] & "\"\n"); return
  let sym = symAddr(lib, cols[1].cstring)
  if sym == nil:
    stderr.write("could not find \"" & cols[1] & "\"\n")
  sym

template timeIt*(output: untyped, label: string, unit=1e-6, places=3,
                 sep="\n", reps=1, body: untyped) =
  ## A simple benchmark harness.  ``output`` should be something like ``echo``
  ## or ``stdout.write`` depending on desired formatting.  ``label`` comes
  ## before time(``reps == 1``)|time statistics(``rep > 1``), while ``sep``
  ## comes after the numbers.
  var dt: RunningStat
  for r in 1..reps:
    let t0 = epochTime()
    body
    dt.push (epochTime() - t0)/unit
  if reps > 1:
    output label, " ", formatFloat(dt.min, ffDecimal, places), "..",
           formatFloat(dt.max, ffDecimal, places), " ",
           formatFloat(dt.mean, ffDecimal, places),
           " +- ",    # Report standard deviation *of the above mean*
           formatFloat(sqrt(dt.varianceS / dt.n.float), ffDecimal, places),
           sep
  else:
    output label, " ", formatFloat(dt.sum, ffDecimal, places), sep

proc writeNumberToFile*(path: string, num: int) =
  ## Best effort attempt to write a single number to a file.
  try:
    let f = open(path, fmWrite)
    f.write $num, '\n'
    f.close
  except Ce:
    stderr.write "cannot open \"", path, "\" to write ", $num, '\n'

var vIOFBF {.importc: "_IOFBF", header: "stdio.h", nodecl.}: cint
var vIOLBF {.importc: "_IOLBF", header: "stdio.h", nodecl.}: cint
var vIONBF {.importc: "_IOFBF", header: "stdio.h", nodecl.}: cint
let IOFBF* = vIOFBF
let IOLBF* = vIOLBF
let IONBF* = vIONBF
proc c_setvbuf*(f: File, buf: pointer, mode: cint, size: csize): cint {.
  importc: "setvbuf", header: "<stdio.h>", tags: [].}

proc open*(fd: cint, mode=fmRead, bufMode=IOFBF, bufSize=4096): File =
  ## Make File from OS-level handle `fd` w/specific mode, buffer mode & size.
  if not result.open(fd, mode):
    raise newException(IOError, "cannot open fd " & $fd & " for mode " & $mode)
  discard c_setvbuf(stdout, nil, bufMode, bufSize.csize)

when defined(linux) or defined(macosx) or defined(freebsd) or defined(openbsd):
  import posix
  proc errstr*(): string = $strerror(errno)

  proc write*(fh: cint, s: string) =
    ## Write a Nim string to a file descriptor
    if write(fh, s.cstring.pointer, s.len) != s.len:
      raise newException(IOError, "cannot write string to file")

when defined(linux):
  when defined(tcc): {.passc: "-D_GNU_SOURCE".}
  type CPUSet*{.importc: "cpu_set_t", header: "<sched.h>", final,pure.} = object
    discard # Need impl, but it is ignored; CPUSet=cpu_set_t, including sizeof
  proc cpu_zero*(set: ptr CPUSet) {.importc: "CPU_ZERO", header: "<sched.h>".}
  proc cpu_set*(cpu: cint; set: ptr CPUSet)
          {.importc: "CPU_SET", header: "<sched.h>".}
  proc getcpu*: cint {.importc: "sched_getcpu", header: "<sched.h>".}
  proc sched_setaffinity*(pid: Pid; sz: csize; mask: ptr CPUSet): cint
          {.importc: "sched_setaffinity", header: "<sched.h>".}

  proc setAffinity*(cpus: openArray[cint] = []) =
    ## Pin current thread to CPUs; No arg is like `setaffinity [getcpu()]`.
    var cs: CPUSet #; cpu_zero(cs.addr)
    if cpus.len == 0:
      cpu_set(getcpu(), cs.addr)
    else:
      for cpu in cpus:
        cpu_set(cpu.cint, cs.addr)
    discard sched_setaffinity(0.Pid, cs.sizeof.csize, cs.addr)
else:
  proc setAffinity*(cpus: openArray[cint] = []) = discard # no-op

proc splitPathName*(path: string, shortestExt=false):
    tuple[dir, name, ext: string] =
  ## Like `os.splitFile` but return longest extensions not shortest (unless
  ## `shortestExt`).  E.g. `"/a/b/c.tar.gz"` => `("/a/b", "c", ".tar.gz")`, but
  ## with `shortest` would be `("/a/b", "c.tar", ".gz")`.
  var namePos = -1
  var dotPos  = -1
  for i in countdown(path.len - 1, 0):  # find start of last path component
    if path[i] in {DirSep, AltSep}:
      namePos = i; break                # *including* the separator
  for i in namePos + 1 ..< path.len:    # find extension within final component
    if path[i] == ExtSep:
      dotPos = i                        # stop @first = longest such extension
      if not shortestExt: break         # or @last = shortest such extension
  if namePos >= 0:
    result.dir = path[0..namePos]
  namePos.inc                           # unconditional: not found => 0
  if dotPos >= 0:
    result.name = path[namePos..dotPos-1]
    result.ext  = path[dotPos..^1]
  else:                                 # not found/no extension
    result.name = path[namePos..^1]
  if result.dir.len > 1:                # strip trailing DirSep except for root
    result.dir.setLen result.dir.len - 1

proc mkdirP*(path: string) =
  ## Create all parent dirs and path itself like Unix `mkdir -p foo/bar/baz`.
  if path.len == 0: return              # nothing to do => must have succeeded
  var path = path
  var sep: int
  while sep != -1:
    sep = path.find(DirSep, sep + 1)
    discard existsOrCreateDir(if sep > 0: path[0..<sep] else: path)

proc mkdirTo*(path: string) =
  ## Ensure leading directory prefix of `path` exists.
  let (dir, _, _) = splitPathName(path)
  if dir.len > 0: mkdirP(dir)

proc mkdirOpen*(path: string, mode=fmRead, bufSize = -1): File =
  ## Wrapper around system.open that ensures leading directory prefix exists.
  mkdirTo(path)
  open(path, mode, bufSize)

template popent(cmd, path, bufSize, mode, modeStr, dfl, dflStr): untyped =
  when defined(Windows):
    proc popen(cmd, mode: cstring): File =
      {.emit: "_popen((const char *)`cmd`, (const char *)`mode`);" .}
    let modeExtra = "b"
  else:
    let modeExtra = ""
  if cmd.len > 0:
    let c = cmd % path                  # Q: Also export $INPUT?
    if (let f = popen(c.cstring, cstring(modeStr & modeExtra)); f != nil):
      if bufSize != -1: discard c_setvbuf(f, nil, 0.cint, bufSize.csize)
      result = f
    else: raise newException(OSError, "cannot popen: \"" & c & "\"")
  elif path.len == 0 or path == "/dev/std" & dflStr:
    if bufSize != -1:                   # typically cancels any pending IO!
      discard c_setvbuf(dfl, nil, 0.cint, bufSize.csize)
    result = dfl
  else: result = open(path, mode, bufSize)

proc popenr*(cmd: string, path="", bufSize = -1): File =
  ## If `cmd.len==0` this is like regular `open(mode=fmRead)` except that "" or
  ## "/dev/stdin" are in-line translated to return `stdin`.  It otherwise wraps
  ## `popen(cmd % path, "rb")`.  So, $1 is how users place `path` in `cmd`.
  popent cmd, path, bufSize, fmRead, "r", stdin, "in"

proc popenw*(cmd: string, path="", bufSize = -1): File =
  ## If `cmd.len==0` this is like regular `open(mode=fmWrite)` except that "" or
  ## "/dev/stdout" are in-line translated to return `stdout`. It otherwise wraps
  ## `popen(cmd % path,"wb")`.  So, $1 is how users place `path` in `cmd`.
  popent cmd, path, bufSize, fmWrite, "w", stdout, "out"

proc pclose*(f: File, cmd: string): cint =
  ## Clean-up for `popen[rw]`.  Returns exit status of popen()d command.
  when defined(Windows):
    proc pclose(a: File): cint {.importc: "_pclose".}
  if cmd.len > 0: f.pclose else: (f.close; 0.cint) # WEXITSTATUS(result)

proc writeContAddrTempFile*(path, extension, content: string): string =
  ## For `path` "/tmp/x/y/z/fooXXXX" and `extension` ".txt", create "/tmp/x/y/z"
  ## if needed & write `content` to "fooHASH.txt" with HASH = a hash(content).
  let digs = count(path, 'X')       # temp file rigamarole
  let hsh  = toHex(content.hash and ((1 shl 16*digs) - 1), digs)
  let oNm  = if digs > 0: path[0 ..< ^digs] & hsh else: path
  let f = mkdirOpen(oNm & extension, fmWrite)
  f.write content
  f.close
  oNm

proc fileNewerThan*(a, b: string): bool =
  ## True if both path `a` & `b` exist and `a` is newer
  try: result = getLastModificationTime(b) < getLastModificationTime(a)
  except Ce: discard

proc fileOlderThan*(a, b: string): bool =
  ## True if both path `a` & `b` exist and `a` is older
  try: result = getLastModificationTime(a) < getLastModificationTime(b)
  except Ce: discard

proc clearDir*(dir: string) =
  ## Best effort removal of the *contents* of `dir`, but not `dir` itself.
  for path in walkPattern(dir/"*"):
    try: removeFile path
    except Ce: removeDir path

import algorithm
proc walkPatSorted*(pattern: string): seq[string] =
  ## This is a glob/filename generation operation but returning a sorted `seq`
  ## the way most Unix shells would.
  for path in walkPattern(pattern): result.add path
  result.sort

proc touch*(path: string) =
  ## Create `path` or update its timestamp to the present - if possible.
  let tm = now().toTime
  if not fileExists(path):
    try: close(open(path, fmWrite))
    except Ce: erru "could not create ", path; return
  try: setLastModificationTime path, tm
  except Ce: erru "could not update time for ", path

import tables
var outs: Table[string, File]

proc autoOpen*(path: string, mode=fmWrite, bufSize = -1): File =
  ## For callers in expressional situations to open files on-demand.
  proc up(f: var File; path: string): File =
    if f == nil: f = mkdirOpen(path, mode, bufSize)
    f
  outs.mgetOrPut(path, nil).up(path)

proc autoClose* =
  ## Close all files opened so far by autoOpen.
  for path, f in outs: (if f != nil: f.close)
  outs.clear

when not defined(windows):
 proc rdRecs*(fd: cint, buf: var string, eor='\0', n=16384): int =
  ## Like read but loop if `end!=eor` (growing `buf` to multiples of `n`).  In
  ## effect, this reads an integral number of recs - which must still be split!
  var o, nR: int
  while (nR = read(fd, buf[o].addr, buf.len - o); nR>0 and buf[o+nR-1] != eor):
    o += nR
    buf.setLen buf.len + n                      # Keeps total len multiple of n,
  result = if nR <= 0: nR else: o+nR            #..but `buf` gets trailing junk.

 proc uRd*[T](f: File, ob: var T): bool =
  ## Unlocked read flat object `ob` from `File`.
  f.ureadBuffer(ob.addr, ob.sizeof) == ob.sizeof

 proc uWr*[T](f: File, ob: var T): bool =
  ## Unlocked write flat object `ob` to `File`.
  f.uriteBuffer(ob.addr, ob.sizeof) == ob.sizeof

 proc wrOb*[T](fd: cint, ob: T): int = fd.write(ob.unsafeAddr, T.sizeof)
  ## Write flat object `ob` to file handle/descriptor `fd`.

 proc wr*[T](fd: cint, ob: T): int {.deprecated: "use `wrOb`".} = fd.wrOb ob

 proc wr0term*(fd: cint, buf: string): int =
  ## Write `buf` as a NUL-terminated string to `fd`.
  fd.write(cast[cstring](buf[0].unsafeAddr), buf.len + 1)

 template IOVecLen(x): untyped = (type(IOVec.iov_len)(x))
 proc wrLine*(fd: cint, buf: string): int =
  ## Write `buf` & then a single newline atomically (`writev` on Linux).
  let nl = '\n'
  let iov = [ IOVec(iov_base: buf[0].unsafeAddr, iov_len: IOVecLen(buf.len)),
              IOVec(iov_base: nl.unsafeAddr    , iov_len: 1) ]
  writev(fd, iov[0].unsafeAddr, 2)

 proc wrLenBuf*(fd: cint, buf: string): int =
  ## Write `int` length prefix & `buf` data atomically (`writev` on Linux).
  let n = buf.len
  let iov = [ IOVec(iov_base: n.unsafeAddr     , iov_len: IOVecLen(n.sizeof)),
              IOVec(iov_base: buf[0].unsafeAddr, iov_len: IOVecLen(buf.len)) ]
  writev(fd, iov[0].unsafeAddr, 2)

 proc wrLenSeq*[T](fd: cint, s: seq[T]): int =
  ## Write `int` length prefixed data of a `seq[T]` atomically (`writev` on
  ## Linux), where `T` are either flat objects or tuples of flat objects (no
  ## indirections allowed).
  let n = s.len * sizeof(T)
  let iov = [ IOVec(iov_base: n.unsafeAddr   , iov_len: IOVecLen(n.sizeof)),
              IOVec(iov_base: s[0].unsafeAddr, iov_len: IOVecLen(n.csize)) ]
  writev(fd, iov[0].unsafeAddr, 2)

proc lgBold*(f: File, s: string) = f.write "\e[1m", s, "\e[22m"
  ## Log to a `File`, `f` with ANSI SGR bold.

proc lgInv*(f: File, s: string) = f.write "\e[7m", s, "\e[27m"
  ## Log to a `File`, `f` with ANSI SGR inverse.

proc run*(cmd: openArray[string], env: StringTableRef=nil, opts={poEchoCmd,
          poUsePath}, dryRun=false, logFile=stderr, logWrite=lgBold): int =
  ## Wrap a sync(`waitForExit`) `os.startProcess` BUT only print (if `dryRun`),
  ## default to use PATH & echo & allow log destination/embellishment overrides.
  if poEchoCmd in opts and logFile != nil:
    logFile.logWrite cmd.join(" "); logFile.write '\n'
  if not dryRun:
    startProcess(cmd[0], "", cmd[1..^1], env, opts - {poEchoCmd}).waitForExit
  else: 0

proc findPathPattern*(pathPattern: string): string =
  ## Search directory containing pathPattern (or ".") for *first* matching name.
  ## Pattern matching is currently substring only.
  let (dir, base, _) = pathPattern.splitFile
  for (_, path) in dir.walkDir(relative=true):
    if base in path:
      result = dir & '/' & path; break

when defined(osx) and not declared(posix_fallocate):  # Compat to Nim < 1.6.12
  type FStore {.importc: "fstore_t", header: "<fcntl.h>", bycopy.} = object
    fst_flags: uint32           ## IN: flags word
    fst_posmode: cint           ## IN: indicates offset field
    fst_offset,                 ## IN: start of the region
      fst_length,               ## IN: size of the region
      fst_bytesalloc: Off       ## OUT: number of bytes allocated
  var F_PEOFPOSMODE {.importc, header: "<fcntl.h>".}: cint
  var F_ALLOCATEALL {.importc, header: "<fcntl.h>".}: uint32
  var F_PREALLOCATE {.importc, header: "<fcntl.h>".}: cint
  proc posix_fallocate*(a1: cint, a2, a3: Off): cint =
    var fst = FStore(fst_flags: F_ALLOCATEALL, fst_posmode: F_PEOFPOSMODE,
                     fst_offset: a2, fst_length: a3)
    # Must also call ftruncate to match what POSIX does. Unlike posix_fallocate,
    # this CAN shrink files.  Could guard w/getFileSize, but caller likely knows
    # present size & has no good reason to call this unless it is growing.
    if fcntl(a1, F_PREALLOCATE, fst.addr) != cint(-1): ftruncate(a1, a2 + a3)
    else: cint(-1)

proc setFileSize*(fh: FileHandle; currSize, newSize: int64): OSErrorCode =
  ## Set the size of open file pointed to by `fh` to `newSize` if >= 0.  Space
  ## is pre-allocated only when cheaper than writing.  To support no exceptions
  ## code, this returns 0 on success, elsewise last OSErrorCode.
  if newSize < 0 or newSize == currSize: return
  when defined(windows):                # GROW|SHRINK FILE
    var szHi = int32(newSize shr 32)
    let szLo = int32(newSize and 0xffffffff)
    if fh.setFilePointer(szLo, szHi.addr, FILE_BEGIN)==INVALID_SET_FILE_POINTER:
      return osLastError()
    if fh.setEndOfFile == 0:
      result = osLastError()
      echo "could not set EOF: ", result
  else:
    let nSz = newSize.Off
    if newSize > currSize:              # GROW FILE
      var e: cint                       # posix_fallocate truncates up as needed
      while (e = posix_fallocate(fh, 0.Off, nSz); e == EINTR): discard
      if e in [EINVAL, EOPNOTSUPP, ENOSYS] and ftruncate(fh, nSz) == -1:
        result = osLastError()          # ftruncate fallback debatable; More FS
      elif e!=0: result = osLastError() #..portable, but SEGV becomes possible.
    else:                               # newSize < currSize: SHRINK FILE
      result = if ftruncate(fh, nSz) == -1: osLastError() else: 0.OSErrorCode

type Mount* = tuple[devNm, mntPt, fsType: string]

proc unescapeCoct(s: string): string = # May be useful as an import {.all.}
  const D = {'0'..'7'}; const O = ord('0') # Octal digits; Octal origin
  var i = 0; while i < s.len:
    if s[i]=='\\' and i+3<s.len and s[i+1] in D and s[i+2] in D and s[i+3] in D:
      result.add char((s[i+1].ord - O)*64 + (s[i+2].ord - O)*8 + s[i+3].ord - O)
      i += 4
    else: result.add s[i]; i += 1

when defined linux:
  iterator mounted*(): Mount =
    ## `for (dev, mPt, fsT) in mounted(): echo dev," -> ",mPt," (",fsT,")"`
    for line in getEnv("MTAB", "/proc/self/mounts").lines:
      if (let f = line.splitWhitespace; f.len >= 3):
        yield (f[0].unescapeCoct, f[1].unescapeCoct, f[2].unescapeCoct)
elif defined(freebsd) or defined(openbsd) or defined(netbsd) or defined(macosx):
  {.emit: """#include <sys/types.h>
    #include <sys/param.h>
    #if defined(__NetBSD__)
    # include <sys/statvfs.h>
    static struct statvfs *mntbuf;
    #else
    # include <sys/mount.h>
    static struct statfs *mntbuf;
    #endif
    static int nim_nMnt(void) { return getmntinfo(&mntbuf, MNT_NOWAIT); }
    static const char *nim_mntF(int i, int field) {
      switch (field) {
        case  0: return mntbuf[i].f_mntfromname;
        case  1: return mntbuf[i].f_mntonname;
        default: return mntbuf[i].f_fstypename; } } """.}
  proc nMnt(): cint {.importc: "nim_nMnt".}
  proc mntF(i, field: cint): cstring {.importc: "nim_mntF".}
  iterator mounted*(): Mount =
    ## `for (dev, mPt, fsT) in mounted(): echo dev," -> ",mPt," (",fsT,")"`
    for i in 0 ..< nMnt(): yield ($mntF(i, 0), $mntF(i, 1), $mntF(i, 2))
elif defined windows:
  {.emit: """#define WIN32_LEAN_AND_MEAN
    #include <windows.h>
    #include <wchar.h>
    #include <stdlib.h>
    static HANDLE vh = INVALID_HANDLE_VALUE;
    static int    began = 0, fallback = 0, phase2 = 0;
    static DWORD  seen = 0;     // Bit i set <=> drive letter 'A'+i yielded
    static WCHAR  vol[MAX_PATH], fs[64], *paths=NULL, *pathp=NULL,
                  drvs[26*4+1] = {L'\0'}, *drvp=NULL; // 26*"X:\<NUL>"+final NUL

    void nimWinVlmReset(void) {
      if (vh != INVALID_HANDLE_VALUE) FindVolumeClose(vh);
      vh = INVALID_HANDLE_VALUE;
      free(paths); paths = pathp = NULL;
      memset(&drvs[0], 0, sizeof drvs); drvp = NULL;
      began = fallback = phase2 = 0; seen = 0; }

    // Phase 2: letters FindFirstVolumeW never lists (mapped network drives,
    // subst, some virtual disks).  Loads vol/fs/paths just like nim_win_load.
    static int nim_win_drive(void) {
      if (!drvp) {
        DWORD n = GetLogicalDriveStringsW(26*4, drvs);
        if (!n || n > 26*4) return 0; // error 26*4 too small
        drvp = drvs; }
      while (*drvp) {
        const WCHAR *d = drvp; DWORD oldMode;
        WCHAR c = d[0] | 0x20;
        drvp += wcslen(drvp) + 1;
        if (c < L'a' || c > L'z' || ((seen >> (c - L'a')) & 1)) continue;
        if (!(paths = pathp = malloc(8 * sizeof(WCHAR)))) return 0;
        wcscpy(vol, d); wcscpy(paths, d); paths[wcslen(d) + 1] = 0;
        SetThreadErrorMode(SEM_FAILCRITICALERRORS, &oldMode);
        GetVolumeInformationW(d, NULL, 0, NULL, NULL, NULL, fs, 64);
        SetThreadErrorMode(oldMode, NULL);
        return 1; }
      return 0; }

    static int nim_win_load(void) {
      free(paths); paths = pathp = NULL;
      fallback = 0; fs[0] = L'\0';          // Raw string: one backslash only!
      if (!phase2) {
        if (!began) {
          began = 1;
          if ((vh = FindFirstVolumeW(vol, MAX_PATH)) == INVALID_HANDLE_VALUE)
            phase2 = 1;
        } else if (!FindNextVolumeW(vh, vol, MAX_PATH)) {
          FindVolumeClose(vh); vh = INVALID_HANDLE_VALUE; phase2 = 1; } }
      if (phase2) return nim_win_drive();
      DWORD oldMode, cap = 256, need;
      SetThreadErrorMode(SEM_FAILCRITICALERRORS, &oldMode); // No media dialogs
      GetVolumeInformationW(vol, NULL, 0, NULL, NULL, NULL, fs, 64);
      SetThreadErrorMode(oldMode, NULL);
      for (;;) {
        WCHAR *p = malloc(cap*sizeof(WCHAR));
        if (!p) break;
        if (GetVolumePathNamesForVolumeNameW(vol, p, cap, &need)) {
          paths = pathp = p; break; }
        DWORD err = GetLastError();
        free(p);
        if (err != ERROR_MORE_DATA) break;
        cap = need > cap ? need : 2*cap; }
      if (!paths || !*paths) {
        free(paths); paths = pathp = NULL;
        fallback = 1; }
      return 1; }

    static int nimUt8(const WCHAR *s, char *out, int cap) {
      return WideCharToMultiByte(CP_UTF8, 0, s, -1, out, cap, NULL, NULL)!=0; }

    static void nimSeen(const WCHAR *mp) {  // Remember X:\ roots yielded so far
      WCHAR c = mp[0] | 0x20;
      if (c >= L'a' && c <= L'z' && mp[1] == L':' && mp[2] == L'\\' && !mp[3])
        seen |= 1u << (c - L'a'); }

    int nimWinVlmNext(char *dev, char *mnt, char *fst) {
      for (;;) {
        const WCHAR *mp;
        if (pathp && *pathp) { mp = pathp; pathp += wcslen(pathp) + 1;
        } else if (fallback) { mp = vol  ; fallback = 0;
        } else {
          if (!nim_win_load()) return 0;
          continue; }
        nimSeen(mp);
        if (!nimUt8(vol,dev,4096)|| !nimUt8(mp,mnt,4096)|| !nimUt8(fs,fst,4096))
          return 0;
        return 1; } }""".}

  proc winReset() {.importc: "nimWinVlmReset".}
  proc winNext(dev, mnt, fs: ptr char): cint {.importc: "nimWinVlmNext".}
  iterator mounted*(): Mount =
    ## `for (dev, mPt, fsT) in mounted(): echo dev," -> ",mPt," (",fsT,")"`
    proc nstr(p: pointer): string = $cast[cstring](p) # addr to nim string
    var d, m, f: array[4096, char]
    winReset(); while winNext(d[0].addr, m[0].addr, f[0].addr) > 0:
      yield (d[0].addr.nstr, m[0].addr.nstr, f[0].addr.nstr)
else: {.error: "Unsupported operating system".}

type FsInfo* = object               ## Portable subset of POSIX `statvfs`
  bSize*: uint64                    ## Allocation Block size in bytes; fr||bSize
  bTotal*, bFree*, bAvail*: uint64  ## Total, free, free-to-non-root; in bSizes
  files*, fFree*: uint64            ## Inodes total & free; 0 if N/A (Windows)

when defined windows:
  {.emit: """#include <windows.h>   // 0 if OK else Win32 errCode.
    #include <stdlib.h>             // Fills o[] w/ bsize,total,free,avail.
    #define NIM_WMAX 32768          // Longest possible NT path, in WCHARs
    static int nimFsInfo(char *path, ULONGLONG *o) {
      WCHAR *w = NULL, *root = NULL; const WCHAR *r;
      ULARGE_INTEGER avail, total, tfree;
      DWORD spc, bps, nfree, ncl, oldMode;
      int err = 0, n = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
      if (n < 2) return n ? ERROR_PATH_NOT_FOUND : (int)GetLastError();
      w    = malloc((n + 1) * sizeof(WCHAR));    // +1: room to append a slash
      root = malloc(NIM_WMAX * sizeof(WCHAR));
      if (!w || !root) { err = ERROR_NOT_ENOUGH_MEMORY; goto done; }
      MultiByteToWideChar(CP_UTF8, 0, path, -1, w, n);
      if (w[n-2] != L'\\' && w[n-2] != L'/') { w[n-1] = L'\\'; w[n] = 0; }
      SetThreadErrorMode(SEM_FAILCRITICALERRORS, &oldMode); // No media dialogs
      r = GetVolumePathNameW(w, root, NIM_WMAX) ? root : w; // Any path -> mount
      if (!GetDiskFreeSpaceExW(r,&avail,&total,&tfree)) err=(int)GetLastError();
      else { // Falls back to count in bytes
        o[0] = GetDiskFreeSpaceW(r,&spc,&bps,&nfree,&ncl)?(ULONGLONG)spc*bps:1;
        o[1] = total.QuadPart / o[0];
        o[2] = tfree.QuadPart / o[0];
        o[3] = avail.QuadPart / o[0]; }
      SetThreadErrorMode(oldMode, NULL);
    done: free(w); free(root); return err; }""".}
  proc nimFsInfo(path: cstring; o: ptr uint64): cint {.importc.}

proc getFsInfo*(path: string): FsInfo =
  ## Like stdlib `getFileInfo`, but for the filesystem holding `path`.  Like
  ## `statvfs`, `path` can be anything in the tree, not only a mount point.
  when defined windows:
    var o: array[4, uint64]
    let e = nimFsInfo(path.cstring, o[0].addr)
    if e != 0: raiseOSError(e.OSErrorCode, path)
    FsInfo(bSize: o[0], bTotal: o[1], bFree: o[2], bAvail: o[3])
  else:
    var s: Statvfs
    if statvfs(path.cstring, s) != 0: raiseOSError(osLastError(), path)
    FsInfo(bSize: (if s.f_frsize != 0: s.f_frsize else: s.f_bsize).uint64,
      bTotal:s.f_blocks.uint64, bFree:s.f_bfree.uint64,bAvail:s.f_bavail.uint64,
      files: s.f_files.uint64 , fFree:s.f_ffree.uint64)

when isMainModule:
  proc testSetFileSize =
    let path = "testFile.txt"
    let f   = open(path, fmReadWrite)
    let ofh = f.getOsFileHandle
    let fd  = when defined(windows): openOsFhandle(ofh, 0).FileHandle else: ofh
    if (let e = ofh.setFileSize(0, 9); e != 0.OSErrorCode): echo "err ", e
    if fd.getFileInfo.size != 9: echo "did not grow"
    if (let e = ofh.setFileSize(9, 1); e != 0.OSErrorCode): echo "err ", e
    if fd.getFileInfo.size != 1: echo "did not shrink"
    if (let e = ofh.setFileSize(1, 5); e != 0.OSErrorCode): echo "err ", e
    if fd.getFileInfo.size != 5: echo "did not re-grow"
    if (let e = ofh.setFileSize(5, 2); e != 0.OSErrorCode): echo "err ", e
    if fd.getFileInfo.size != 2: echo "did not re-shrink"
    f.close                     # should also close fd according to MSDN
    removeFile path
  testSetFileSize()
