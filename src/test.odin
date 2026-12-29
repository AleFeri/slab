package slab

// slab --script FILE [folder]: runs commands without a window, for tests.
// Uses the same event handling, frame building and drawing as the real thing.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:image"
import "core:image/png"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import ObjC "core:sys/darwin/ObjectiveC"
import NS "vendor:darwin/AppKit"

test_confirm: bool // the answer to every question
test_pick: string // what is chosen in every menu
test_menu: string // what was in the last one

test_run :: proc(script: string) {
	data, err := os.read_entire_file(script, context.allocator)
	if err != nil do fatal("cannot read the script")
	gfx_fit(1440, 900, 2)
	windows_restore()
	failed := 0

	settle :: proc() { // run background jobs to completion
		deadline := time.tick_add(time.tick_now(), 20 * time.Second)
		for {
			NS.scoped_autoreleasepool()
			apps_tick()
			busy := false
			for w in mac.windows {
				enter(w)
				frame_build()
				if win.wake_at != {} && time.tick_diff(win.wake_at, time.tick_now()) >= 0 do win.wake_at = {}
				b := active_buffer()
				if app.disk_files || app.git.stale || app.git.stale_log || app.search_due != {} || app.blame_due != {} || b != nil && b.marks_old do busy = true
			}
			if !busy && jobs.pending == 0 do break // drawing can start one
			if time.tick_diff(deadline, time.tick_now()) > 0 do fatal(fmt.tprintf("jobs did not finish: %d pending, disk %v, status %v %v, log %v %v, search %v, blame %v", jobs.pending, app.disk_files, app.git.stale, app.git.running, app.git.stale_log, app.git.log_running, app.search_due != {}, app.blame_due != {}))
			time.sleep(2 * time.Millisecond)
		}
	}
	unescape :: proc(s: string) -> string {
		a, _ := strings.replace_all(s, `\n`, "\n")
		b, _ := strings.replace_all(a, `\t`, "\t")
		return b
	}
	settle()
	n := 0
	for raw in strings.split_lines(string(data)) {
		n += 1
		line := strings.trim_left_space(raw)
		if line == "" || line[0] == '#' do continue
		cmd, _, rest := strings.partition(line, " ")
		check :: proc(n: int, what, got, want: string, failed: ^int) {
			if got == want do return
			failed^ += 1
			fmt.printfln("FAIL line %d: %s\n  got  %q\n  want %q", n, what, got, want)
		}
		switch cmd {
		case "size":
			f := strings.fields(rest)
			gfx_fit(f32(parse_uint(f[0])), f32(parse_uint(f[1])), 2)
		case "open": open_path(strings.has_prefix(rest, "/") || strings.has_prefix(rest, "ssh://") ? rest : strings.concatenate({app.root, "/", rest}))
		case "type":
			for r in unescape(rest) {
				bytes, w := runtime.encode_rune(r)
				if r == '\n' do handle_key({code = KEY_RETURN})
				else if r == '\t' do handle_key({code = KEY_TAB})
				else do insert_text(string(bytes[:w]))
			}
		case "paste":
			clipboard_set(unescape(rest))
			handle_key({r = 'v', mods = {.Cmd}, code = 9})
		case "key": // key cmd+shift+z [times]
			f := strings.fields(rest)
			k := Key{code = 0xFFFF}
			for part in strings.split(f[0], "+") do switch part {
			case "cmd": k.mods += {.Cmd}
			case "shift": k.mods += {.Shift}
			case "ctrl": k.mods += {.Ctrl}
			case "alt": k.mods += {.Alt}
			case "left": k.code = KEY_LEFT
			case "right": k.code = KEY_RIGHT
			case "up": k.code = KEY_UP
			case "down": k.code = KEY_DOWN
			case "home": k.code = KEY_HOME
			case "end": k.code = KEY_END
			case "pageup": k.code = KEY_PAGE_UP
			case "pagedown": k.code = KEY_PAGE_DOWN
			case "enter": k.code = KEY_RETURN
			case "tab": k.code = KEY_TAB
			case "esc": k.code = KEY_ESCAPE
			case "backspace": k.code = KEY_BACKSPACE
			case "delete": k.code = KEY_DELETE
			case "space": k.r = ' '
			case: k.r = rune(part[0])
			}
			for _ in 0 ..< max(len(f) > 1 ? parse_uint(f[1]) : 1, 1) do handle_key(k)
			win.redraw = false
			frame_build()
			if win.redraw do frame_build()
		case "click", "rclick", "move", "drag", "dclick": // x y; negative x counts from the right edge
			f := strings.fields(rest)
			x, _ := strconv.parse_f32(f[0])
			y, _ := strconv.parse_f32(f[1])
			if x < 0 do x += gfx.size.x
			if y < 0 do y += gfx.size.y
			input.mouse = {x, y}
			app.by_key = false
			switch cmd {
			case "click", "dclick":
				for c in 1 ..= (cmd == "click" ? 1 : 2) {
					input.down, input.pressed, input.clicks = true, true, c
					frame_build()
					input.down, input.released = false, true
					frame_build()
				}
			case "rclick":
				input.right_pressed = true
				frame_build()
			case "drag": // from the last click position
				input.down = true
				frame_build()
				input.down = false
				frame_build()
			case "move": frame_build()
			}
		case "press": // hold the button, for a following drag
			f := strings.fields(rest)
			x, _ := strconv.parse_f32(f[0])
			y, _ := strconv.parse_f32(f[1])
			if x < 0 do x += gfx.size.x
			input.mouse = {x, y}
			input.down, input.pressed, input.clicks = true, true, 1
			frame_build()
		case "scroll":
			dy, _ := strconv.parse_f32(rest)
			input.scroll = {0, -dy}
			frame_build()
		case "expect-focus": // what has the keyboard
			it := focused_item()
			check(n, "focus", it == nil ? "nothing" : fmt.tprintf("%v %s", it.role, it.label), rest, &failed)
		case "expect-item": // role and label of something on screen, then its state
			sb := strings.builder_make(context.temp_allocator)
			found := false
			for it in win.items {
				s := fmt.tprintf("%v %s%s%s", it.role, it.label, it.on ? " on" : "", it.off ? " off" : "")
				if s == rest do found = true
				fmt.sbprintf(&sb, "%s; ", s)
			}
			check(n, "item", found ? rest : strings.to_string(sb), rest, &failed)
		case "menu", "expect-menu": // a command of the menu bar, and whether it is enabled
			name, _, want := strings.partition(rest, " ")
			c, _ := reflect.enum_from_name(Command, name)
			ok := command(c, run = cmd == "menu")
			check(n, "menu", ok ? "on" : "off", cmd == "menu" ? "on" : want, &failed)
		case "expect-text": // on screen, as one piece. Only in debug builds
			clear(&test_texts)
			frame_build()
			found := false
			for s in test_texts do if s == rest do found = true
			check(n, "text on screen", found ? rest : strings.join(test_texts[:], "; ", context.temp_allocator), rest, &failed)
			clear(&test_texts)
		case "expect-notice": check(n, "notice", app.notice[:app.notice == "" ? 0 : app.notice_shown], unescape(rest), &failed)
		case "expect-popup": check(n, "popup", test_menu, rest, &failed) // the last one
		case "expect-side": check(n, "sidebar", fmt.tprint(int(app.side_w)), rest, &failed)
		case "use", "focus": // what is called so on screen: a click on it, or the keyboard goes there
			frame_build() // where it is now
			at: ^Item
			for &it in win.items do if it.label == rest do at = &it
			if at == nil do check(n, cmd, "not there", rest, &failed)
			else if cmd == "use" do press_item(at^)
			else {
				focus_item(at)
				app.by_key = true
			}
			frame_build()
		case "case": app.match_case = rest == "on"
		case "tick": // one turn of the loop, while the jobs still run
			apps_tick()
			frame_build()
		case "theme": theme_set(!strings.has_prefix(rest, "light"), strings.has_suffix(rest, "contrast"))
		case "view": show_view(rest == "git" ? .Git : rest == "search" ? .Search : .Files)
		case "message":
			set_field(&app.commit, unescape(rest))
		case "commit": commit_now()
		case "sync": sync_now()
		case "confirm": test_confirm = rest == "yes"
		case "pick": test_pick = rest
		case "discard": ask_discard(rest == "", rest)
		case "trash": ask_trash(strings.concatenate({app.root, "/", rest}, context.temp_allocator))
		case "rename": open_palette(.Rename, strings.concatenate({app.root, "/", rest}, context.temp_allocator))
		case "restart": // quit and start again
			app_shutdown()
			old := slice.clone(mac.windows[:], context.temp_allocator)
			w := window_new()
			window_active(w)
			window_use(w)
			app_init(rest)
			for o in old do window_free(o)
			windows_restore()
			settle()
		case "expect-windows": // the projects that are open, * has the keyboard
			sb := strings.builder_make(context.temp_allocator)
			for w, i in mac.windows do fmt.sbprintf(&sb, "%s%s%s", i > 0 ? " " : "", project_name(w.app.root), w == mac.front ? "*" : "")
			check(n, "windows", strings.to_string(sb), rest, &failed)
		case "expect-cursor":
			b := active_buffer()
			check(n, "cursor", fmt.tprintf("%d tabs, byte %d", len(app.tabs), b.cursor), rest, &failed)
		case "stage": stage(app.git, {path = rest}, true)
		case "unstage": git_op(app.git, "Unstage", {"reset", "-q", "--", rest})
		case "changes": // open the diff of a changed file
			for c in app.git.status.changes do if c.path == rest do open_change(c, c.y == ' ')
		case "sleep": time.sleep(time.Duration(parse_uint(rest)) * time.Millisecond)
		case "sh":
			out, ok := run(app.root, {"/bin/sh", "-c", rest}, true)
			if !ok {
				failed += 1
				fmt.printfln("FAIL line %d: sh %s\n%s", n, rest, string(out))
			}
			app.disk_files = true
			refresh_git()
		case "wait": settle()
		case "expect": check(n, "text", string(active_buffer().text[:]), unescape(rest), &failed)
		case "expect-sel":
			got := selected_text()
			if b := active_buffer(); b != nil {
				lo, hi := selection(b)
				got = string(b.text[lo:hi])
			} else if d := active_diff(); d != nil {
				lo, hi := diff_selection(d)
				got = string(d.side[d.picked].text[lo:hi])
			}
			check(n, "selection", got, unescape(rest), &failed)
		case "expect-file":
			name, _, want := strings.partition(rest, " ")
			got, _, _ := file_read(strings.concatenate({app.root, "/", name}))
			want, _ = strings.replace_all(want, `\r`, "\r")
			check(n, name, string(got), unescape(want), &failed)
		case "expect-tab": check(n, "tab", len(app.tabs) == 0 ? "none" : base_name(active_buffer() != nil ? active_buffer().path : app.tabs[app.active].diff.path), rest, &failed)
		case "expect-state": check(n, "state", fmt.tprintf("changes=%d ahead=%d hits=%d notice=%s", len(app.git.status.changes), app.git.status.ahead, app.results == nil ? 0 : app.results.hit_count, app.notice), rest, &failed)
		case "expect-repo": check(n, "repo", app.git.path == "" ? "none" : app.git.name, rest, &failed)
		case "expect-message": check(n, "message", string(app.commit.text[:]), rest, &failed)
		case "expect-counts": // of changes, in every repository
			sb := strings.builder_make()
			for r, i in app.repos do fmt.sbprintf(&sb, "%s%s=%d", i > 0 ? " " : "", r.name, change_count(r))
			check(n, "counts", strings.to_string(sb), rest, &failed)
		case "expect-list": // of the palette
			sb := strings.builder_make()
			for p, i in app.pal_items do fmt.sbprintf(&sb, "%s%s", i > 0 ? " " : "", p.label)
			check(n, "list", strings.to_string(sb), rest, &failed)
		case "expect-found": // files with hits
			sb := strings.builder_make()
			for f, i in app.results.hits do fmt.sbprintf(&sb, "%s%s", i > 0 ? " " : "", f.path)
			check(n, "found", strings.to_string(sb), rest, &failed)
		case "expect-splits": check(n, "splits", fmt.tprintf("%.2f %.2f", app.git_split, app.diff_split), rest, &failed)
		case "expect-diff": // l:r pairs, * marks a change
			d := app.tabs[app.active].diff
			sb := strings.builder_make()
			for r, i in d.rows do fmt.sbprintf(&sb, "%s%d:%d%s", i > 0 ? " " : "", r.l, r.r, r.changed ? "*" : "")
			check(n, "diff", strings.to_string(sb), rest, &failed)
		case "expect-marks": // lines that are + added or ~ changed, with - above or _ below them where lines were removed
			sb := strings.builder_make(context.temp_allocator)
			for m, l in active_buffer().marks {
				if .Removed_Above in m do fmt.sbprintf(&sb, "-%d ", l + 1)
				if .Added in m do fmt.sbprintf(&sb, "+%d ", l + 1)
				if .Changed in m do fmt.sbprintf(&sb, "~%d ", l + 1)
				if .Removed_Below in m do fmt.sbprintf(&sb, "_%d ", l + 1)
			}
			check(n, "marks", strings.trim_space(strings.to_string(sb)), rest, &failed)
		case "bench": // average time to build and render a frame
			settle()
			frame_build()
			t := time.tick_now()
			for _ in 0 ..< 200 do frame_build()
			build := time.duration_milliseconds(time.tick_since(t))/200
			w, h := gfx.px.x, gfx.px.y
			px := make([]u32, w*h)
			t = time.tick_now()
			for _ in 0 ..< 100 do gfx_draw(raw_data(px), w, w, h)
			draw := time.duration_milliseconds(time.tick_since(t))/100
			delete(px)
			fmt.printfln("%s: frame build %.3f ms, %d quads, draw %.2f ms", rest, build, gfx.quad_count, draw)
		case "shot":
			settle()
			screenshot(rest)
		case:
			fatal(fmt.tprintf("line %d: unknown command %s", n, cmd))
		}
		for i := 0; i < len(mac.windows); i += 1 do if w := mac.windows[i]; w.close { // as the main loop does
			w.close = false
			enter(w)
			if len(mac.windows) > 1 && window_leave() {
				window_free(w)
				i -= 1
			}
		}
		window_use(mac.front)
		free_all(context.temp_allocator)
	}
	fmt.println(failed == 0 ? "ok" : fmt.tprintf("%d failed", failed))
	os.exit(failed == 0 ? 0 : 1)
}

test_texts: [dynamic]string // what was drawn

screenshot :: proc(path: string) {
	NS.scoped_autoreleasepool()
	w, h := gfx.px.x, gfx.px.y
	px := make([]u32, w*h)
	defer delete(px)
	gfx_draw(raw_data(px), w, w, h)
	rgb := make([][3]u8, w*h)
	defer delete(rgb)
	for p, i in px do rgb[i] = {u8(p >> 16), u8(p >> 8), u8(p)}
	// image.pixels_to_image does not compile in this Odin nightly
	raw := runtime.Raw_Dynamic_Array{raw_data(rgb), len(rgb)*3, len(rgb)*3, runtime.nil_allocator()}
	img := image.Image{width = w, height = h, channels = 3, depth = 8}
	img.pixels = transmute([dynamic]u8)raw
	if err := png.save_to_file(path, &img); err != nil do fmt.println("screenshot failed:", err)
}
