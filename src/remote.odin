package slab

// Folders on another computer. Their paths look like ssh://user@host/home/user/code and work wherever a path does:
// the few procedures at the end that touch files, and run, send those to remote.py, which runs there. One ssh for
// each computer carries everything, also several requests at once. The main thread never waits for a connection to be
// made, only for answers on one that is up, and not for long.

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

REMOTE_PY :: #load("remote.py", string)
REMOTE_READY :: "\x00slab\x00" // what it says first. A login may have printed something before
MAIN_PATIENCE :: 4 * time.Second // without a sign of life

Host :: struct {
	name:    string, // ssh://user@host, or with :port. ssh takes it like this
	mutex:   sync.Mutex,
	state:   enum {Down, Connecting, Up, Ending},
	process: os.Process,
	from:    posix.FD,
	heard:   time.Tick,
	number:  u32,
	calls:   map[u32]^Call, // waiting for an answer
	events:  [dynamic][]u8, // what changed on disk there, for the main thread
	send:    sync.Mutex, // for to
	to:      posix.FD, // -1 when closed
	was_up:  bool, // these are for the main thread only
	trying:  bool,
	tries:   int,
	retry:   time.Tick,
}

Call :: struct {done: sync.Sema, answered: bool, code: u32, body: []u8}

hosts: [dynamic]^Host // never freed
hosts_mutex: sync.Mutex
@(thread_local) is_main: bool

// The computer a path is on, nil for this one, and the path there.
remote :: proc(path: string) -> (h: ^Host, there: string) {
	if !strings.has_prefix(path, "ssh://") do return nil, path
	n := strings.index_byte(path[6:], '/')
	name := n < 0 ? path : path[:6 + n]
	there = n < 0 || len(path) == 7 + n ? "/" : path[6 + n:]
	sync.guard(&hosts_mutex)
	for o in hosts do if o.name == name do return o, there
	a := runtime.heap_allocator()
	h = new(Host, a)
	h.name = strings.clone(name, a)
	h.calls.allocator, h.events.allocator, hosts.allocator = a, a, a
	h.to = -1
	append(&hosts, h)
	return
}

// Also takes user@host:folder, as scp does. Without a / in front the folder is in the home folder.
remote_path :: proc(s: string) -> string { // "" when it is not one
	if strings.has_prefix(s, "ssh://") do return len(s) > 6 ? strings.trim_right(s, "/") : ""
	at := strings.index_byte(s, ':')
	if at <= 0 || s[0] == '-' || strings.contains_any(s[:at], "/ ") do return ""
	folder := strings.trim_right(s[at + 1:], "/")
	if strings.has_prefix(folder, "~") do folder = strings.trim_left(folder[1:], "/")
	else if strings.has_prefix(s[at + 1:], "/") do return strings.concatenate({"ssh://", s[:at], folder}, context.temp_allocator)
	return strings.concatenate({"ssh://", s[:at], "/~", folder == "" ? "" : "/", folder}, context.temp_allocator)
}

remote_down :: proc(path: string) -> bool {
	h, _ := remote(path)
	return h != nil && sync.atomic_load(&h.state) != .Up
}

host_label :: proc(h: ^Host) -> string {return h.name[6:]}

// Sends a request and waits for its answer. The fields are one piece of memory from the allocator, with the list of them.
call :: proc(h: ^Host, fields: ..string, allocator := context.temp_allocator) -> (out: []string, err: os.Error) {
	c := new(Call, runtime.heap_allocator())
	defer free(c, runtime.heap_allocator())
	sync.lock(&h.mutex)
	if h.state != .Up {
		sync.unlock(&h.mutex)
		return nil, .Broken_Pipe
	}
	h.number = max(h.number + 1, 1) // 0 is for events
	number := h.number
	h.calls[number] = c
	sync.unlock(&h.mutex)

	size := 8
	for f in fields do size += 4 + len(f)
	msg := make([]u8, size, runtime.heap_allocator())
	(^[2]u32le)(raw_data(msg))^ = {u32le(number), u32le(size - 8)}
	at := 8
	for f in fields {
		put_size(msg[at:], u32(len(f)))
		copy(msg[at + 4:], f)
		at += 4 + len(f)
	}
	sync.lock(&h.send)
	if h.to >= 0 do write_all(h.to, msg) // when this fails the connection is about to end, which answers the call
	sync.unlock(&h.send)
	delete(msg, runtime.heap_allocator())

	start := time.tick_now()
	patience := fields[0] == "trash" ? time.Minute : MAIN_PATIENCE // that may have to copy
	for !sync.sema_wait_with_timeout(&c.done, time.Second/4) do if is_main { // the others wait until ssh gives up
		sync.lock(&h.mutex)
		if h.state != .Up || min(time.tick_since(start), time.tick_since(h.heard)) > patience {
			if h.state == .Up {
				h.state = .Ending
				_ = os.process_kill(h.process)
			}
			sync.unlock(&h.mutex)
			break
		}
		sync.unlock(&h.mutex)
	}
	sync.lock(&h.mutex) // the reader is done with the call after this
	delete_key(&h.calls, number)
	sync.unlock(&h.mutex)
	defer delete(c.body, runtime.heap_allocator())
	if !c.answered do return nil, .Broken_Pipe
	#partial switch posix.Errno(c.code) {
	case .NONE: return split_fields(c.body, allocator), nil
	case .ENOENT: return nil, .Not_Exist
	case .EEXIST: return nil, .Exist
	case: return nil, posix.Errno(c.code)
	}
}

put_size :: #force_inline proc(to: []u8, n: u32) {
	v := transmute([4]u8)u32le(n)
	copy(to, v[:])
}

split_fields :: proc(body: []u8, allocator: runtime.Allocator) -> []string {
	body := string(body)
	body = strings.clone(body, allocator)
	size :: proc(s: string, at: int) -> int {return int(s[at]) | int(s[at + 1]) << 8 | int(s[at + 2]) << 16 | int(s[at + 3]) << 24}
	n := 0
	for at := 0; at < len(body); at += 4 + size(body, at) do n += 1
	out := make([]string, n, allocator)
	at := 0
	for &f in out {
		end := at + 4 + size(body, at)
		f = body[at + 4:end]
		at = end
	}
	return out
}

number_in :: proc(s: string) -> int {
	n, _ := strconv.parse_int(s, 10)
	return n
}

write_all :: proc(fd: posix.FD, data: []u8) -> bool {
	data := data
	for len(data) > 0 {
		n := posix.write(fd, raw_data(data), len(data))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return false
		data = data[n:]
	}
	return true
}

// Starts ssh and remote.py, on a thread that may wait. Says what went wrong, "" when it is up.
connect :: proc(h: ^Host) -> (why: string) {
	for {
		sync.lock(&h.mutex)
		state := h.state
		if state == .Down do h.state = .Connecting
		sync.unlock(&h.mutex)
		if state == .Up do return ""
		if state == .Down do break
		time.sleep(10 * time.Millisecond) // another thread is at it
	}
	fail :: proc(h: ^Host, why: string) -> string {
		sync.lock(&h.mutex)
		h.state = .Down
		sync.unlock(&h.mutex)
		return why
	}
	ssh := os.get_env("SLAB_SSH", context.temp_allocator) // for tests
	if ssh == "" do ssh = "/usr/bin/ssh"
	// a login shell, so that git and its hooks find what they find in a terminal there
	start := fmt.tprintf(`exec "$SHELL" -lc 'exec python3 -c "import sys; exec(sys.stdin.buffer.read(%d))"'`, len(REMOTE_PY))
	command := []string{ssh, "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
		"-o", "ClearAllForwardings=yes", "--", h.name, start}
	log_path := session_path(fmt.tprintf("ssh-%016x.log", hash.fnv64a(transmute([]u8)h.name)))

	sync.lock(&spawn)
	log, _ := os.open(log_path, {.Write, .Create, .Trunc})
	in_r, in_w, err1 := os.pipe()
	out_r, out_w, err2 := os.pipe()
	p: os.Process
	err := err1 != nil ? err1 : err2
	if err == nil do p, err = os.process_start({command = command, stdin = in_r, stdout = out_w, stderr = log})
	for f in ([]^os.File{log, in_r, out_w}) do if f != nil do os.close(f)
	// the files are only needed for their descriptors from here on
	to, from := posix.FD(-1), posix.FD(-1)
	if in_w != nil {
		to = posix.dup(posix.FD(os.fd(in_w)))
		os.close(in_w)
	}
	if out_r != nil {
		from = posix.dup(posix.FD(os.fd(out_r)))
		os.close(out_r)
	}
	for fd in ([]posix.FD{to, from}) do posix.fcntl(fd, .SETFD, i32(posix.FD_CLOEXEC))
	posix.fcntl(to, posix.FCNTL_Cmd(73), i32(1)) // F_SETNOSIGPIPE: when ssh is gone a write fails, and nothing more
	sync.unlock(&spawn)

	ready := false
	if err == nil && write_all(to, transmute([]u8)string(REMOTE_PY)) {
		said := make([dynamic]u8, context.temp_allocator)
		give_up := time.tick_add(time.tick_now(), 25 * time.Second)
		for !ready {
			left := time.duration_milliseconds(time.tick_diff(time.tick_now(), give_up))
			fds := posix.pollfd{fd = from, events = {.IN}}
			if left <= 0 || posix.poll(&fds, 1, i32(left)) <= 0 do break
			buf: [512]u8
			n := posix.read(from, &buf[0], len(buf))
			if n <= 0 do break
			append(&said, ..buf[:n])
			ready = strings.has_suffix(string(said[:]), REMOTE_READY)
		}
	}
	if !ready {
		posix.close(to)
		posix.close(from)
		if err != nil do return fail(h, strings.clone(error_text(err)))
		_ = os.process_kill(p)
		_, _ = os.process_wait(p)
		text, _ := os.read_entire_file(log_path, context.temp_allocator)
		why = "It did not answer."
		rest := string(text)
		for l in strings.split_lines_iterator(&rest) do if s := strings.trim_space(l); s != "" && !strings.contains(s, "nsupported option") do why = s
		return fail(h, strings.clone(why))
	}
	sync.lock(&h.send)
	h.to = to
	sync.unlock(&h.send)
	sync.lock(&h.mutex)
	h.from, h.process, h.state, h.heard = from, p, .Up, time.tick_now()
	sync.unlock(&h.mutex)
	context.allocator = runtime.heap_allocator() // the thread outlives this job, and the arena that goes with it
	thread.run_with_poly_data(h, host_reader)
	return ""
}

// Hands out the answers until the connection ends.
host_reader :: proc(h: ^Host) {
	context.allocator = runtime.heap_allocator()
	read_all :: proc(h: ^Host, data: []u8) -> bool {
		data := data
		for len(data) > 0 {
			n := posix.read(h.from, raw_data(data), len(data))
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 do return false
			data = data[n:]
			sync.lock(&h.mutex)
			h.heard = time.tick_now()
			sync.unlock(&h.mutex)
		}
		return true
	}
	for {
		head: [12]u8
		if !read_all(h, head[:]) do break
		v := transmute([3]u32le)head
		body := make([]u8, int(v[2]))
		if !read_all(h, body) {
			delete(body)
			break
		}
		sync.lock(&h.mutex)
		if v[0] == 0 {
			append(&h.events, body)
			wake_main()
		} else if c := h.calls[u32(v[0])]; c != nil {
			c.answered, c.code, c.body = true, u32(v[1]), body
			delete_key(&h.calls, u32(v[0]))
			sync.sema_post(&c.done)
		} else do delete(body) // nobody waits for it any more
		sync.unlock(&h.mutex)
	}
	_ = os.process_kill(h.process) // so that no write to it can hang
	sync.lock(&h.send)
	posix.close(h.to)
	h.to = -1
	sync.unlock(&h.send)
	posix.close(h.from)
	_, _ = os.process_wait(h.process)
	sync.lock(&h.mutex)
	for _, c in h.calls do sync.sema_post(&c.done)
	clear(&h.calls)
	h.state = .Down
	sync.unlock(&h.mutex)
	wake_main()
}

// --- on the main thread

// Opens a folder or a file there, once connected. The last one asked for wins.
open_remote :: proc(path: string, remember := false) {
	h, _ := remote(path)
	app.open_gen += 1
	delete(app.opening)
	app.opening = strings.clone(host_label(h))
	if app.root == "" {
		delete(app.want)
		app.want = strings.clone(path)
	}
	j := job_make(.Connect, path)
	j.gen = app.open_gen
	if remember do j.what = "remember"
	job_start(j)
	win.redraw = true
}

opened_remote :: proc(j: ^Job) {
	if j.gen != app.open_gen do return
	delete(app.opening)
	app.opening = ""
	h, _ := remote(j.repo)
	if !j.ok {
		notify(fmt.tprintf("Could not open %s on %s\n%s", j.text, host_label(h), j.message), bad = true)
		return
	}
	if j.args[1] == "f" {
		w := window_for(j.args[0])
		if w == nil do w = j.branch != "" && !under(app.root, h.name) ? open_folder(j.branch) : win
		else if w != win {
			window_front(w)
			if app.root == "" && len(app.tabs) == 0 do win.close = true
		}
		enter(w)
		open_file(j.args[0])
	} else if win != mac.front && app.root == "" && window_with(j.args[0]) == nil { // restored, or left meanwhile: it stays behind
		set_root(j.args[0])
		if gfx.px.x > 0 do gfx_fit(f32(gfx.px.x)/gfx.backing, f32(gfx.px.y)/gfx.backing, gfx.backing)
		windows_save()
	} else do open_folder(j.args[0])
	if j.what == "remember" { // where it is, for Open Remote
		data, _ := os.read_entire_file(session_path("remotes"), context.temp_allocator)
		line := strings.concatenate({len(data) > 0 && data[len(data) - 1] != '\n' ? "\n" : "", j.repo, "\n"}, context.temp_allocator)
		_ = os.write_entire_file(session_path("remotes"), transmute([]u8)strings.concatenate({string(data), line}, context.temp_allocator))
	}
}

// The places to look for folders: a line each in the file remotes, such as user@host:code
remotes_load :: proc() {
	data, _ := os.read_entire_file(session_path("remotes"), context.temp_allocator)
	text := string(data)
	old := app.remotes
	app.remotes = {}
	for l in strings.split_lines_iterator(&text) {
		place := remote_path(strings.trim_space(l))
		if place == "" do continue
		known := false
		for o in app.remotes do if o.repo == place do known = true
		if known do continue
		j := job_make(.Remotes, place)
		for &o in old do if o != nil && o.repo == place && o.ok { // shown until there is news
			append(&app.remotes, o)
			o = nil
			known = true
			break
		}
		if !known do append(&app.remotes, job_make(.Remotes, place)) // empty: still looking
		job_start(j)
	}
	for o in old do job_free(o)
	delete(old)
}

remotes_loaded :: proc(j: ^Job) {
	for &o in app.remotes do if o.repo == j.repo {
		if !j.ok {
			h, _ := remote(j.repo)
			o.gen = -1 // not looking any more
			notify(fmt.tprintf("Could not connect to %s\n%s", host_label(h), j.message), bad = true)
			break
		}
		job_free(o)
		o = j
		app.pal_dirty = true
		return
	}
	job_free(j)
}

// Every turn: what changed there, and connections that ended.
remote_tick :: proc() {
	for h in hosts {
		events: [dynamic][]u8
		sync.lock(&h.mutex)
		state := h.state
		if len(h.events) > 0 {
			events = h.events
			h.events = make([dynamic][]u8, runtime.heap_allocator())
		}
		sync.unlock(&h.mutex)
		for body in events {
			for f in split_fields(body, context.temp_allocator) do if len(f) > 1 {
				p := strings.concatenate({h.name, f[1:]}, context.temp_allocator)
				for w in mac.windows {
					enter(w)
					if under(p, app.root) || repo_of(p) != nil do disk_event(p, f[0] == '1')
				}
			}
			delete(body, runtime.heap_allocator())
		}
		delete(events)

		used := make([dynamic]^Window, context.temp_allocator)
		for w in mac.windows do if window_on(w, h) do append(&used, w)
		if state == .Up {
			if len(used) > 0 do h.was_up = true
			continue
		}
		if h.was_up && len(used) > 0 && state == .Down && !h.trying {
			if h.tries == 0 && h.retry == {} {
				for w in used {
					enter(w)
					notify(fmt.tprintf("Lost the connection to %s. Trying again…\nEdits are kept and saved once it is back.", host_label(h)), stay = true)
				}
				h.retry = time.tick_now()
			}
			if left := time.tick_diff(time.tick_now(), h.retry); left > 0 do wake_in(left)
			else {
				h.trying = true
				j := job_make(.Connect, h.name)
				j.n = 1
				job_start(j)
			}
		}
	}
}

reconnected :: proc(j: ^Job) {
	WAIT := [?]time.Duration{1, 2, 5, 10, 30}
	h, _ := remote(j.repo)
	h.trying = false
	if !j.ok {
		h.retry = time.tick_add(time.tick_now(), WAIT[min(h.tries, len(WAIT) - 1)]*time.Second)
		h.tries += 1
		return
	}
	h.tries, h.retry = 0, {}
	for w in mac.windows do if window_on(w, h) {
		enter(w)
		save_all() // before looking at what changed: a file whose answer was lost is as we left it
		app.disk_files = true
		refresh_git()
		notify(fmt.tprintf("Connected to %s again", host_label(h)))
	}
	watch_remote(h)
}

window_on :: proc(w: ^Window, h: ^Host) -> bool { // it shows something of that computer
	for t in w.app.tabs do if t.buf != nil && under(t.buf.path, h.name) do return true
	return under(w.app.root, h.name)
}

// Tells it all folders to watch: a new list replaces the old one.
watch_remote :: proc(h: ^Host) {
	ask := make([dynamic]string, context.temp_allocator)
	append(&ask, "watch")
	for w in mac.windows do if under(w.app.root, h.name) {
		enter(w)
		_, there := remote(app.root)
		append(&ask, there)
		if git := git_above(); git != "" do append(&ask, git[len(h.name):])
	}
	call(h, ..ask[:])
}

// Looks at all open files, those of one computer with one question.
buffers_reload :: proc() {
	for t in app.tabs do if t.buf != nil && !strings.has_prefix(t.buf.path, "ssh://") do buffer_reload(t.buf)
	for h in hosts {
		ask := make([dynamic]string, context.temp_allocator)
		append(&ask, "stat")
		for t in app.tabs do if t.buf != nil && under(t.buf.path, h.name) do append(&ask, t.buf.path[len(h.name):])
		if len(ask) == 1 do continue
		out, err := call(h, ..ask[:])
		if err != nil do continue
		i := 0
		for t in app.tabs do if t.buf != nil && under(t.buf.path, h.name) {
			if out[i] == "f" && time_in(out[i + 2]) != t.buf.disk_time do buffer_reload(t.buf)
			i += 3
		}
	}
}

time_in :: proc(s: string) -> time.Time {return time.from_nanoseconds(i64(number_in(s)))}

search_remote :: proc(j: ^Job, h: ^Host, there: string) {
	names := strings.join(j.files[:], "\x00")
	out, _ := call(h, "grep", there, fmt.tprint(j.gen), j.match_case ? "1" : "0", j.match_case ? j.text : strings.to_lower(j.text), names, allocator = context.allocator)
	found := make([dynamic]File_Hits)
	for at := 0; at < len(out); {
		hits := make([]Hit, number_in(out[at + 1]))
		path := j.files[number_in(out[at])]
		at += 2
		for &hit in hits {
			hit = {line = number_in(out[at]), col = number_in(out[at + 1]), at = number_in(out[at + 2]), text = out[at + 3], len = len(j.text)}
			at += 4
		}
		append(&found, File_Hits{path = path, hits = hits})
		j.hit_count += len(hits)
	}
	j.hits = found[:]
}

// --- files, here or there

file_stat :: proc(path: string, link := false) -> (kind: u8, size: int, at: time.Time, err: os.Error) { // 'd', 'f' or 'o'
	if h, there := remote(path); h != nil {
		out := call(h, link ? "lstat" : "stat", there) or_return
		if out[0] == "" do return 0, 0, {}, .Not_Exist
		return out[0][0], number_in(out[1]), time_in(out[2]), nil
	}
	st: posix.stat_t
	c := strings.clone_to_cstring(path, context.temp_allocator)
	if (link ? posix.lstat(c, &st) : posix.stat(c, &st)) != .OK {
		e := posix.errno()
		return 0, 0, {}, e == .ENOENT ? os.Error(os.General_Error.Not_Exist) : e
	}
	kind = posix.S_ISDIR(st.st_mode) ? 'd' : posix.S_ISREG(st.st_mode) ? 'f' : 'o'
	return kind, int(st.st_size), time.unix(i64(st.st_mtim.tv_sec), i64(st.st_mtim.tv_nsec)), nil
}

file_exists :: proc(path: string) -> bool {
	kind, _, _, _ := file_stat(path)
	return kind != 0
}

is_dir :: proc(path: string) -> bool {
	kind, _, _, _ := file_stat(path)
	return kind == 'd'
}

file_read :: proc(path: string, allocator := context.allocator) -> (data: []u8, at: time.Time, err: os.Error) {
	if h, there := remote(path); h != nil {
		out := call(h, "read", there) or_return
		return transmute([]u8)strings.clone(out[1], allocator), time_in(out[0]), nil
	}
	at, _ = os.modification_time_by_path(path)
	data, err = os.read_entire_file(path, allocator)
	return
}

file_write :: proc(path: string, data: []u8) -> os.Error {
	if h, there := remote(path); h != nil {
		_, err := call(h, "write", there, string(data))
		return err
	}
	return os.write_entire_file(path, data) // keeps the inode, so links and permissions survive
}

file_rename :: proc(from, to: string) -> os.Error {
	h, there := remote(from)
	if h == nil do return os.rename(from, to)
	_, err := call(h, "rename", there, to[len(h.name):])
	return err
}

make_dirs :: proc(path: string) -> os.Error {
	h, there := remote(path)
	if h == nil do return os.make_directory_all(path)
	_, err := call(h, "mkdirs", there)
	return err
}
