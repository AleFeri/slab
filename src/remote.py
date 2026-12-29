# The other end of remote.odin. slab sends this file over ssh and it runs until its input ends: nothing is installed.
# A message is a number, a size and fields, each with its own size. Every request gets a thread and one answer with
# the same number, after an error code. Number 0 is for what changed on disk. Paths are bytes, as they are on disk.
import collections, ctypes, os, select, shutil, stat, struct, subprocess, sys, threading, time, urllib.parse

inp, out, out_lock = sys.stdin.buffer, os.dup(1), threading.Lock()
os.dup2(2, 1) # nothing else may write between the messages

DARWIN = {36: 63, 39: 66, 40: 62, 122: 69} # the common errors that have another number there
MAX_HITS, MAX_SEARCH_SIZE = 5000, 8*1024*1024 # as in project.odin

def send(number, error, fields):
	parts = []
	for f in fields:
		if isinstance(f, int): f = b'%d' % f
		parts += struct.pack('<I', len(f)), f
	body = b''.join(parts)
	data = memoryview(struct.pack('<III', number, error, len(body)) + body)
	with out_lock:
		while data: data = data[os.write(out, data):]

def home(path): # /~/x is x in the home folder
	return os.path.expanduser(b'~') + path[2:] if path[:2] == b'/~' and path[2:3] in (b'', b'/') else path

def has_git(path): return os.path.lexists(path + b'/.git')

def read_dir(path): # as read_dir in project.odin: folders first, then by name
	found = []
	with os.scandir(path) as entries:
		for e in entries:
			if e.name not in (b'.git', b'.DS_Store'): found.append((not e.is_dir(), e.name.lower(), e.name))
	return [(not no_dir, name) for no_dir, _, name in sorted(found)]

def op_open(path):
	path = os.path.realpath(home(path), strict=True) if sys.version_info >= (3, 10) else os.path.realpath(home(path))
	if stat.S_ISDIR(os.stat(path).st_mode): return [b'd', path, b'']
	repo = os.path.dirname(path)
	while len(repo) > 1 and not has_git(repo): repo = os.path.dirname(repo)
	return [b'f', path, repo if len(repo) > 1 else b''] # and the repository it is in

def op_list(path): # the folders in it, those with a repository first
	path = os.path.realpath(home(path))
	if has_git(path): return [path]
	dirs = [(not has_git(path + b'/' + name), name) for is_dir, name in read_dir(path) if is_dir and name[:1] != b'.']
	dirs.sort(key=lambda d: d[0])
	return [path] + [(b'-' if plain else b'g') + name for plain, name in dirs]

def op_read(path):
	with open(path, 'rb') as f:
		at = os.fstat(f.fileno()).st_mtime_ns
		return [at, f.read()]

def op_write(path, data):
	with open(path, 'wb') as f: f.write(data)
	return [os.stat(path).st_mtime_ns]

def op_save(path, seen, data): # unless it is not as it was seen
	try: at = os.stat(path).st_mtime_ns
	except OSError: at = None
	if seen and at is not None and at != int(seen):
		with open(path, 'rb') as f:
			if f.read() != data: return [b'changed', at]
		return [b'saved', at] # by us, when the connection was lost before the answer
	return [b'saved'] + op_write(path, data)

def op_stat(*paths, look=os.stat): # kind, size and time of each
	fields = []
	for p in paths:
		try:
			s = look(p)
			fields += b'd' if stat.S_ISDIR(s.st_mode) else b'f' if stat.S_ISREG(s.st_mode) else b'o', s.st_size, s.st_mtime_ns
		except OSError: fields += b'', 0, 0
	return fields

def op_lstat(*paths): return op_stat(*paths, look=os.lstat)

def op_dirs(*paths):
	fields = []
	for p in paths:
		try: entries = read_dir(p)
		except OSError: entries = []
		fields.append(len(entries))
		fields += [(b'd' if is_dir else b'f') + name for is_dir, name in entries]
	return fields

def op_repos(root): # as repos_scan in project.odin
	def dirs(path):
		try: return [path + b'/' + name for is_dir, name in read_dir(path) if is_dir]
		except OSError: return []
	os.scandir(root).close() # an error is not the same as no repositories
	paths = []
	if has_git(root):
		paths.append(root)
		for d in dirs(root):
			name = os.path.basename(d)
			if name[:1] == b'.' or name in (b'node_modules', b'vendor'): continue
			paths += [d] if has_git(d) else [s for s in dirs(d) if has_git(s)]
		multi = len(paths) > 1
	else:
		paths = [d for d in dirs(root) if has_git(d)]
		multi = len(paths) > 0
	up = root
	while not paths and len(up) > 1:
		if has_git(up): paths = [up]
		up = os.path.dirname(up)
	return [int(multi)] + paths

def op_rename(old, new):
	os.rename(old, new)
	return []

def op_mkdirs(path):
	os.makedirs(path, exist_ok=True)
	return []

def op_trash(path): # where the desktop looks for it
	base = os.path.expanduser(b'~/.Trash' if sys.platform == 'darwin' else b'~/.local/share/Trash')
	files = base if sys.platform == 'darwin' else base + b'/files'
	os.lstat(path)
	os.makedirs(files, exist_ok=True)
	name = first = os.path.basename(path)
	n = 1
	while os.path.lexists(files + b'/' + name) or os.path.lexists(base + b'/info/' + name + b'.trashinfo'):
		n += 1
		name = first + b'.%d' % n
	if files != base:
		os.makedirs(base + b'/info', exist_ok=True)
		with open(base + b'/info/' + name + b'.trashinfo', 'x') as f:
			f.write('[Trash Info]\nPath=%s\nDeletionDate=%s\n' % (urllib.parse.quote(path), time.strftime('%Y-%m-%dT%H:%M:%S')))
	shutil.move(os.fsdecode(path), os.fsdecode(files + b'/' + name))
	return []

def op_walk(root): # the files of a folder without git, as walk in project.odin
	files = []
	def walk(rel, depth):
		try: entries = read_dir(root + b'/' + rel)
		except OSError: return
		for is_dir, name in entries:
			if len(files) > 100000: return
			if not is_dir: files.append(rel + name)
			elif name[:1] != b'.' and name != b'node_modules' and depth < 20: walk(rel + name + b'/', depth + 1)
	walk(b'', 0)
	return files

def op_run(cwd, with_stderr, env_count, *rest):
	n = int(env_count)
	env = dict(os.environb)
	env.update(e.split(b'=', 1) for e in rest[:n])
	p = subprocess.run(rest[n:], cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
		stderr=subprocess.STDOUT if with_stderr == b'1' else subprocess.DEVNULL)
	return [p.returncode & 255, p.stdout]

newest_search = {} # by folder: two windows can search at the same time

def op_grep(root, number, match_case, needle, names): # as search_files and find_all in project.odin
	number = int(number)
	newest_search[root] = max(newest_search.get(root, 0), number)
	fields, count = [], 0
	for index, name in enumerate(names.split(b'\0')):
		if count >= MAX_HITS or number < newest_search[root]: break
		try: fd = os.open(root + b'/' + name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
		except OSError: continue
		try:
			s, data = os.fstat(fd), b''
			if stat.S_ISREG(s.st_mode) and 0 < s.st_size < MAX_SEARCH_SIZE: data = os.read(fd, s.st_size)
		except OSError: continue
		finally: os.close(fd)
		if data.find(b'\0', 0, 8192) >= 0: continue
		low = data if match_case == b'1' else data.lower()
		at, line, scanned, hits = low.find(needle), 0, 0, []
		while at >= 0 and len(hits) < MAX_HITS*4:
			line += data.count(b'\n', scanned, at)
			scanned = at
			line_start = data.rfind(b'\n', 0, at) + 1
			end = data.find(b'\n', at, at + 200)
			if end < 0: end = min(len(data), at + 200)
			start = line_start
			while start < at and data[start] in b' \t': start += 1
			if at - start > 40: start = at - 30
			while start < at and data[start] & 0xC0 == 0x80: start += 1
			hits += line, at - line_start, at - start, data[start:max(end, at + len(needle))]
			at = low.find(needle, at + len(needle))
		if hits:
			fields += [index, len(hits)//4] + hits
			count += len(hits)//4
	return fields

# --- what changes on disk

SKIP = {b'node_modules', b'__pycache__', b'.venv', b'venv', b'site-packages', b'.cache', b'.gradle', b'.next', b'target', b'Pods'}
SKIP_GIT = {b'objects', b'logs', b'hooks', b'info', b'lfs'}
MAX_WATCHED = 50000 # folders, those near the top first
CREATE, DELETE, CLOSE_WRITE, MOVED_FROM, MOVED_TO = 0x100, 0x200, 0x8, 0x40, 0x80
ONLYDIR, DONT_FOLLOW, IS_DIR, OVERFLOW, IGNORED = 0x1000000, 0x2000000, 0x40000000, 0x4000, 0x8000
watching = None # closing this ends the watcher before

def op_watch(*roots):
	global watching
	if watching is not None: os.close(watching)
	stop, watching = os.pipe()
	if sys.platform == 'linux': threading.Thread(target=watch, args=(roots, stop), daemon=True).start()
	return []

def watch(roots, stop):
	libc = ctypes.CDLL(None)
	fd = libc.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
	if fd < 0: return
	dirs, todo, changed, due = {}, collections.deque(roots), set(), 0
	while True:
		wait = 0 if todo else max(due - time.monotonic(), 0) if changed else None
		ready = select.select([fd, stop], [], [], wait)[0]
		if stop in ready: break
		for _ in range(min(len(todo), 100)): # a few at a time, so what is seen already is told soon
			d = todo.popleft()
			if len(dirs) >= MAX_WATCHED: continue
			wd = libc.inotify_add_watch(fd, d, CREATE | DELETE | CLOSE_WRITE | MOVED_FROM | MOVED_TO | ONLYDIR | DONT_FOLLOW)
			if wd < 0: continue
			dirs[wd] = d
			skip = SKIP_GIT if b'/.git/' in d + b'/' else SKIP
			try:
				with os.scandir(d) as entries: todo += [e.path for e in entries if e.is_dir(follow_symlinks=False) and e.name not in skip]
			except OSError: pass
		if fd in ready:
			if not changed: due = time.monotonic() + 0.25
			data, at = os.read(fd, 65536), 0
			while at < len(data):
				wd, mask, _, size = struct.unpack_from('iIII', data, at)
				name = data[at + 16:at + 16 + size].rstrip(b'\0')
				at += 16 + size
				if mask & OVERFLOW: changed.update(b'1' + r for r in roots)
				if mask & IGNORED: dirs.pop(wd, None)
				if wd not in dirs or not name: continue
				path = dirs[wd] + b'/' + name
				changed.add(b'0' + path)
				if mask & IS_DIR and mask & (CREATE | MOVED_TO) and name not in (SKIP_GIT if b'/.git/' in path else SKIP): todo.append(path)
				if mask & IS_DIR and mask & MOVED_FROM:
					for old in [w for w, d in dirs.items() if (d + b'/').startswith(path + b'/')]:
						libc.inotify_rm_watch(fd, old)
						del dirs[old]
		if changed and not todo and time.monotonic() >= due:
			send(0, 0, changed if len(changed) < 2000 else [b'1' + r for r in roots])
			changed = set()
	os.close(fd)
	os.close(stop)

# ---

def answer(number, op, args):
	try: error, fields = 0, globals()['op_' + op.decode()](*args)
	except OSError as e: error, fields = DARWIN.get(e.errno, e.errno) or 5, []
	except Exception: error, fields = 22, []
	send(number, error, fields)

os.write(out, b'\0slab\0')
while True:
	head = inp.read(8)
	if len(head) < 8: os._exit(0)
	number, size = struct.unpack('<II', head)
	body, fields, at = inp.read(size), [], 0
	if len(body) < size: os._exit(0)
	while at < size:
		n = struct.unpack_from('<I', body, at)[0]
		fields.append(body[at + 4:at + 4 + n])
		at += 4 + n
	threading.Thread(target=answer, args=(number, fields[0], fields[1:]), daemon=True).start()
