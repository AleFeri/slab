package slab

// One window for each open project. All state of a window is in one block, and app, input and win point into that of
// the window in hand, so the rest of the code does not care how many there are.

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import CF "core:sys/darwin/CoreFoundation"
import CA "vendor:darwin/QuartzCore"
import NS "vendor:darwin/AppKit"

Window :: struct {
	app:         App,
	input:       Input,
	screen:      Screen,
	items:       [dynamic]Item,
	texts:       [64*1024]u8, // of the labels in items. They are also read between frames
	texts_used:  int,

	window:      ^NS.Window, // nil until the main loop has made it, and in tests
	view:        ^NS.View,
	show:        enum {No, Front, Behind}, // once its next frame is drawn
	used:        int,  // higher had the keyboard later
	unseen:      bool, // the app was activated since it had the keyboard
	close:       bool,
	closed:      bool, // the block stays, as jobs may still point to it
	redraw:      bool,
	wake_at:     time.Tick,
	marked:      string, // text of an unfinished input method composition
	cursor:      enum {Arrow, IBeam, Resize, Resize_Down},
	drag_window: bool, // press on empty title bar
	open_dialog: bool,
	link:        ^CA.DisplayLink, // runs while something scrolls
	linked:      bool,
	ticked:      bool, // since the last frame
	idle:        int, // ticks without a scroll
	pad, wheel:  [2]f32, // pixels still to go
	part:        [2]f32, // of a pixel, left over
}

win:   ^Window
app:   ^App
input: ^Input

window_use :: proc "contextless" (w: ^Window) {
	win, app, input, gfx.screen = w, &w.app, &w.input, &w.screen
}

// Works on another window until the end of the scope.
@(deferred_out = window_use)
enter :: proc "contextless" (w: ^Window) -> (was: ^Window) {
	was = win
	window_use(w)
	return
}

// An empty window, the size of the one in hand. The main loop gives it a real one.
window_new :: proc() -> ^Window {
	w := new(Window)
	from := win
	if from == nil do window_use(w)
	enter(w)
	gfx.set = &no_glyphs
	app.side_w = SIDE_W
	app.zoom = 1
	app.git = &no_repo
	for f in ([]^Buffer{&app.find, &app.replace, &app.search, &app.search_with, &app.commit, &app.pal}) {
		buffer_init(f)
		f.single = f != &app.commit
	}
	_ = virtual.arena_init_growing(&app.tree_arena, 256*1024)
	if from != nil && from.screen.px.x > 0 do gfx_fit(f32(from.screen.px.x)/from.screen.backing, f32(from.screen.px.y)/from.screen.backing, from.screen.backing)
	win.redraw = true
	append(&mac.windows, w)
	return w
}

window_front :: proc(w: ^Window) {
	w.show = .Front
	w.redraw = true
	window_active(w)
}

window_active :: proc(w: ^Window) { // it has the keyboard
	if mac.front != nil do mac.front.redraw = true
	mac.front = w
	mac.uses += 1
	w.used = mac.uses
	w.redraw = true
}

window_next :: proc(dir: int) {
	i, _ := slice.linear_search(mac.windows[:], mac.front) // win may still have the keyboard
	n := len(mac.windows)
	if n > 1 do window_front(mac.windows[(i + dir + n) % n])
}

windows_by_use :: proc() -> []^Window {
	out := slice.clone(mac.windows[:], context.temp_allocator)
	slice.stable_sort_by(out, proc(a, b: ^Window) -> bool {return a.used > b.used})
	return out
}

window_with :: proc(root: string) -> ^Window {
	for w in mac.windows do if w.app.root == root && root != "" do return w
	return nil
}

window_for :: proc(file: string) -> (best: ^Window) { // the innermost project it is in
	for w in mac.windows do if under(file, w.app.root) && (best == nil || len(w.app.root) > len(best.app.root)) do best = w
	return
}

// Shows a folder: in the window that has it, or in this one when it is empty, or else in a new one.
open_folder :: proc(path: string) -> ^Window {
	path := strings.clone(real_path(path), context.temp_allocator)
	w := window_with(path)
	if w == nil {
		w = win
		if app.root != "" || app.opening != "" do w = window_new()
		enter(w)
		set_root(path)
		if gfx.px.x > 0 do gfx_fit(f32(gfx.px.x)/gfx.backing, f32(gfx.px.y)/gfx.backing, gfx.backing) // it has its own zoom
	} else if win != w && app.root == "" && app.opening == "" && len(app.tabs) == 0 do win.close = true // it was made for this
	window_front(w)
	windows_save()
	return w
}

// The folders that were open are the lines of the file last, the one in front first.
windows_save :: proc() {
	if len(mac.restore) > 0 do return // not all of them are back yet
	sb := strings.builder_make(context.temp_allocator)
	for w in windows_by_use() do if root := w.app.root != "" ? w.app.root : w.app.want; root != "" && !w.closed do fmt.sbprintln(&sb, root)
	if len(sb.buf) > 0 do _ = os.write_entire_file(session_path("last"), sb.buf[:])
}

// The others that were open, behind the first window.
windows_restore :: proc() {
	for path in mac.restore {
		if window_with(path) == nil {
			enter(window_new())
			win.show = .Behind
			if strings.has_prefix(path, "ssh://") do open_remote(path)
			else do set_root(path)
			if gfx.px.x > 0 do gfx_fit(f32(gfx.px.x)/gfx.backing, f32(gfx.px.y)/gfx.backing, gfx.backing)
		}
		delete(path)
	}
	clear(&mac.restore)
	windows_save()
}

// Saves the files of this window. Returns false when the user wants to stay.
window_leave :: proc() -> bool {
	save_all()
	for t in app.tabs do if b := t.buf; b != nil && b.dirty {
		if !confirm(fmt.tprintf("“%s” is not saved", base_name(b.path)), b.conflict ? "It also changed on disk. Overwrite it with your version?" : "The file could not be written. Close and lose the edits?", b.conflict ? "Overwrite" : "Close", lost = true) do return false
		if b.conflict do buffer_save(b, force = true)
	}
	if app.root != "" do session_save()
	return true
}

// After window_leave. Not for the last window.
window_free :: proc(w: ^Window) {
	enter(w)
	w.closed = true
	sync.atomic_store(&app.search_gen, -1) // a search still running stops
	host, _ := remote(app.root)
	watch_stop()
	window_unmake()
	for t in app.tabs do tab_free(t)
	for r in app.repos do repo_free(r)
	for j in ([]^Job{app.files, app.all_files, app.branches, app.results, app.blame}) do job_free(j)
	for j in app.remotes do job_free(j)
	for k in app.expanded do delete(k)
	for s in app.closed do delete(s)
	virtual.arena_destroy(&app.tree_arena)
	for f in ([]^Buffer{&app.find, &app.replace, &app.search, &app.search_with, &app.commit, &app.pal}) do buffer_clear(f)
	for s in ([]string{app.root, app.want, app.frame, app.opening, app.target, app.notice, app.op_running, app.pal_path, w.marked}) do delete(s)
	delete(app.tabs)
	delete(app.repos)
	delete(app.remotes)
	delete(app.expanded)
	delete(app.closed)
	delete(app.pal_items)
	delete(w.items)
	gfx_leave_glyphs()
	for s in gfx.surfaces do if s != nil do CF.Release(CF.TypeRef(s))
	w.app = {}
	w.app.search_gen = -1
	w.items, w.marked = nil, ""
	gfx.surfaces = {}

	i, _ := slice.linear_search(mac.windows[:], w)
	ordered_remove(&mac.windows, i)
	if host != nil do watch_remote(host)
	for o in mac.windows do o.app.pal_dirty = true // its list may name what is gone
	if mac.pointer == w do mac.pointer = nil
	if mac.front == w do window_front(windows_by_use()[0])
	windows_save()
}

// What the jobs of a window that is gone still have to say.
job_orphaned :: proc(j: ^Job) {
	jobs.pending -= 1
	enter(mac.front)
	if j.kind == .Connect && j.n == 1 do reconnected(j)
	if j.kind == .Update do update_finished(j)
	if j.kind == .Op && !j.ok && j.what != "Fetch" {
		why := git_reason(j.message)
		notify(fmt.tprintf("%s failed in %s\n%s", j.what, base_name(j.repo), why != "" ? why : j.message), bad = true, more = why != "" ? j.message : "")
	}
	for s in j.sides do delete(s)
	job_free(j)
}

// --- the list of projects: the open ones, then those that were open before

projects_load :: proc() {
	Known :: struct {root: string, at: time.Time}
	known := make([dynamic]Known, context.temp_allocator)
	files, _ := os.read_all_directory_by_path(mac.state_dir, context.temp_allocator)
	for f in files do if len(f.name) == 16 {
		data, err := os.read_entire_file(f.fullpath, context.temp_allocator)
		line, _, _ := strings.partition(string(data), "\n")
		if err != nil || !strings.has_prefix(line, "root /") && !strings.has_prefix(line, "root ssh://") do continue
		if root := line[5:]; root[0] != '/' || os.is_dir(root) do append(&known, Known{root, f.modification_time})
	}
	slice.sort_by(known[:], proc(a, b: Known) -> bool {return time.diff(b.at, a.at) > 0})
	for s in mac.projects do delete(s)
	clear(&mac.projects)
	for k in known do append(&mac.projects, strings.clone(k.root))
	for w in mac.windows do w.app.pal_dirty = true // the lists point to the old ones
}

project_name :: proc(root: string) -> string {
	h, there := remote(root)
	return root == "" ? "slab" : there == "/" ? host_label(h) : base_name(root)
}

project_place :: proc(root: string) -> string { // where it is
	if h, there := remote(root); h != nil do return fmt.tprintf("%s, %s", dir_name(there), host_label(h))
	home := os.get_env("HOME", context.temp_allocator)
	dir := dir_name(root)
	return under(dir, home) ? fmt.tprintf("~%s", dir[len(home):]) : dir
}
