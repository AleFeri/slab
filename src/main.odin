package slab

// Window, event loop and the few Objective-C callbacks AppKit insists on.
// The loop sleeps in nextEvent and only draws when something changed.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import CG "core:sys/darwin/CoreGraphics"
import ObjC "core:sys/darwin/ObjectiveC"
import NS "vendor:darwin/AppKit"
import CA "vendor:darwin/QuartzCore"

Mod :: enum u8 {Shift, Ctrl, Alt, Cmd}
Mods :: bit_set[Mod; u8]
Key :: struct {
	code: u16,  // hardware key, for keys without a character
	r:    rune, // lowercase character, shift applied (so Cmd+/ works on layouts where / is shifted)
	mods: Mods,
}
KEY_RETURN :: 36
KEY_TAB :: 48
KEY_BACKSPACE :: 51
KEY_ESCAPE :: 53
KEY_ENTER :: 76
KEY_HOME :: 115
KEY_PAGE_UP :: 116
KEY_DELETE :: 117
KEY_END :: 119
KEY_PAGE_DOWN :: 121
KEY_LEFT :: 123
KEY_RIGHT :: 124
KEY_DOWN :: 125
KEY_UP :: 126

Input :: struct {
	mouse:          [2]f32,
	scroll:         [2]f32,
	down:           bool,
	pressed:        bool,
	released:       bool,
	right_pressed:  bool,
	middle_pressed: bool,
	clicks:         int,
	mods:           Mods,
}

// What the windows share. The rest is in Window, see windows.odin.
mac: struct {
	app:       ^NS.Application,
	view_class: ObjC.Class,
	menu_target: ^NS.View, // also the delegate of the app. In no window, so that all of them can close
	ctx:       runtime.Context,
	windows:   [dynamic]^Window, // in the order they were opened, never empty
	front:     ^Window, // has the keyboard, or had it last
	uses:      int,     // counts the times that changed
	state_dir: string,
	pointer:   ^Window, // the mouse was there last
	restore:   [dynamic]string, // projects still to open at the start
	projects:  [dynamic]string, // that were open once, the latest first
	menu_pick: int,
	next_code: u16,  // the key of the system for the next window, such as ⌘\ on Italian keyboards
	next_mods: Mods, // none when it is not known
	headless:  bool,
	wake_pending: bool,
}

fatal :: proc(msg: string) -> ! {
	fmt.eprintln("slab:", msg)
	os.exit(1)
}

// Runs the loop again no later than d from now.
wake_in :: proc(d: time.Duration) {
	t := time.tick_add(time.tick_now(), d)
	if win.wake_at == {} || time.tick_diff(t, win.wake_at) > 0 do win.wake_at = t
}

// Safe from any thread.
wake_main :: proc() {
	if mac.app == nil || sync.atomic_exchange(&mac.wake_pending, true) do return
	NS.scoped_autoreleasepool()
	ev := NS.Event.otherEventWithType(.ApplicationDefined, {}, {}, 0, 0, nil, 0, 0, 0)
	mac.app->postEvent(ev, false)
}

window_of :: proc "contextless" (view: id) -> ^Window { // nil before it is all there
	for w in mac.windows do if w.view != nil && id(w.view) == view do return w
	return nil
}

// Builds the quads for the current state. Mouse edges are consumed by the first build.
frame_build :: proc() {
	if input.pressed do app.leave = false
	for attempt in 0 ..< 2 {
		gfx_begin()
		win.cursor = .Arrow
		ui()
		input.pressed, input.released, input.right_pressed, input.middle_pressed = false, false, false, false
		input.scroll = {}
		if !gfx.atlas_full do break
		atlas_reset()
	}
}

screen_rect :: proc "contextless" (r: Rect) -> CG.Rect {
	if win.window == nil do return {{CG.Float(r.x), CG.Float(r.y)}, {CG.Float(r.w), CG.Float(r.h)}}
	k := gfx.scale/gfx.backing
	return win.window->convertRectToScreen({{CG.Float(r.x*k), CG.Float((gfx.size.y - r.y - r.h)*k)}, {CG.Float(r.w*k), CG.Float(r.h*k)}})
}

fit_window :: proc() {
	b := win.view->bounds()
	scale := f32(win.window->backingScaleFactor())
	gfx_fit(f32(b.size.width), f32(b.size.height), scale)
	gfx.layer->setContentsScale(CG.Float(scale))
}

mods_from :: proc(f: NS.EventModifierFlags) -> (m: Mods) {
	if .Shift in f do m += {.Shift}
	if .Control in f do m += {.Ctrl}
	if .Option in f do m += {.Alt}
	if .Command in f do m += {.Cmd}
	return
}

handle_event :: proc(ev: ^NS.Event) {
	mouse_pos :: proc(ev: ^NS.Event) -> [2]f32 {
		p := ev->locationInWindow()
		k := gfx.backing/gfx.scale
		return {f32(p.x)*k, gfx.size.y - f32(p.y)*k}
	}
	if ev->type() == .ApplicationDefined {
		sync.atomic_store(&mac.wake_pending, false)
		return
	}
	w: ^Window
	for o in mac.windows do if o.window != nil && o.window == ev->window() do w = o
	if w == nil { // of a panel, or of none
		mac.app->sendEvent(ev)
		return
	}
	enter(w)
	input.mods = mods_from(ev->modifierFlags())
	#partial switch ev->type() {
	case .LeftMouseDown, .RightMouseDown, .OtherMouseDown, .MouseMoved, .ScrollWheel:
		if old := mac.pointer; old != w {
			if old != nil { // nothing is under the mouse there any more
				old.input.mouse = {-1, -1}
				old.redraw = true
			}
			mac.pointer = w
		}
	}
	#partial switch ev->type() {
	case .KeyDown:
		win.redraw = true
		chars := ev->charactersIgnoringModifiers()->odinString()
		key := Key{code = ev->keyCode(), mods = input.mods}
		for r in chars {key.r = r; break}
		if key.r >= 'A' && key.r <= 'Z' do key.r += 32
		if win.marked == "" {
			if handle_key(key) do return
			if .Cmd in key.mods {
				mac.app->mainMenu()->performKeyEquivalent(ev)
				return
			}
			if .Ctrl in key.mods || (key.r >= 0xF700 && key.r <= 0xF8FF) || key.r < ' ' || key.r == 0x7f do return
		}
		win.view->inputContext()->handleEvent(ev)
		return
	case .LeftMouseDown, .LeftMouseUp, .RightMouseDown, .OtherMouseDown:
		input.mouse = mouse_pos(ev)
		app.by_key = false
		#partial switch ev->type() {
		case .LeftMouseDown:
			input.down, input.pressed, input.clicks = true, true, int(ev->clickCount())
		case .LeftMouseUp:
			input.down, input.released = false, true
		case .RightMouseDown:
			input.right_pressed = true
		case .OtherMouseDown:
			input.middle_pressed = true
		}
		frame_build() // one build per click, so a fast down+up is never lost
		win.redraw = true
		if win.drag_window {
			win.drag_window = false
			if ev->clickCount() == 2 do win.window->performZoom(nil)
			else do win.window->performWindowDragWithEvent(ev)
			input.down = false
			return
		}
	case .MouseMoved, .LeftMouseDragged, .MouseExited:
		input.mouse = mouse_pos(ev)
		app.by_key = false
		win.redraw = true
	case .ScrollWheel:
		input.mouse = mouse_pos(ev)
		d := [2]f32{f32(ev->scrollingDeltaX()), f32(ev->scrollingDeltaY())}*gfx.backing
		if ev->hasPreciseScrollingDeltas() do win.pad += d
		else do for v, i in d {
			if v*win.wheel[i] < 0 do win.wheel[i] = 0 // turned back
			win.wheel[i] += v*20
		}
		win.idle = 0
		if !win.linked {
			win.linked, win.ticked = true, false
			win.link->setPaused(false)
		}
	}
	mac.app->sendEvent(ev)
}

// Once per refresh of the display while something scrolls. Events come at their own pace: with a frame for each, some
// refreshes would show two steps and others none. So each tick goes a part of the way that is left. That is most of it
// for a trackpad, which has to stay with the finger, and less for a wheel, whose clicks are far apart.
scroll_tick :: proc "c" (self: id, cmd: SEL, link: ^CA.DisplayLink) {
	context = mac.ctx
	w := window_of(self)
	if w == nil do return
	enter(w)
	win.idle += 1
	dt := f32(link->targetTimestamp() - link->timestamp())
	ease :: proc(left: ^[2]f32, k: f32) {
		for &v, i in left {
			step := abs(v) < 1 ? v : v*k
			win.part[i] += step
			v -= step
		}
	}
	ease(&win.pad, 1 - math.exp(-dt/0.008))
	ease(&win.wheel, 1 - math.exp(-dt/0.04))
	// whole pixels, the rest is for a later tick: rounded away, a slow scroll would stick
	if px := ([2]f32{math.trunc(win.part.x), math.trunc(win.part.y)}); px != {} {
		win.part -= px
		input.scroll += px/gfx.scale
		win.redraw = true
		win.idle = 0
	}
	if win.idle > 12 {
		win.linked = false
		win.part = {}
		link->setPaused(true)
		gfx_trim()
	}
	if win.redraw {
		win.ticked = true
		wake_main()
	}
}

popup_menu :: proc(items: []string) -> int { // index or -1
	if mac.headless {
		delete(test_menu)
		test_menu = strings.join(items, ", ")
		for s, i in items do if s != "" && s == test_pick do return i
		return -1
	}
	menu := NS.Menu.alloc()->init()
	defer menu->release()
	menu->setAutoenablesItems(false)
	for s, i in items {
		if s == "" {
			menu->addItem(NS.MenuItem.separatorItem())
			continue
		}
		item := NS.MenuItem.alloc()->initWithTitle(nsstr(s), ObjC.sel_registerName("menuPick:"), NS.AT(""))
		item->setTarget(NS.id(win.view))
		item->setTag(NS.Integer(i))
		menu->addItem(item)
		item->release()
	}
	mac.menu_pick = -1
	k := gfx.scale/gfx.backing
	menu->popUpMenuPositioningItem(nil, {CG.Float(input.mouse.x*k), CG.Float((gfx.size.y - input.mouse.y)*k)}, win.view)
	input.down = false
	return mac.menu_pick
}

// lost: there is no way back, so ↩ alone does not do it
confirm :: proc(title, detail, action: string, lost := false) -> bool {
	if mac.headless do return test_confirm
	a := NS.Alert.alloc()->init()
	defer a->release()
	a->setMessageText(nsstr(title))
	a->setInformativeText(nsstr(detail))
	yes := a->addButtonWithTitle(nsstr(lost ? fmt.tprintf("%s  ⌘⌫", action) : action))
	if lost {
		yes->setKeyEquivalent(NS.AT("\x7f")) // what ⌫ sends; \x08 never matches
		yes->setKeyEquivalentModifierMask({.Command})
		intrinsics.objc_send(nil, yes, "setHasDestructiveAction:", bool(true))
	}
	a->addButtonWithTitle(NS.AT("Cancel"))
	input.down = false
	if win.window != nil && win != mac.front { // show what the question is about
		window_active(win)
		win.window->makeKeyAndOrderFront(nil)
	}
	defer win.window->makeKeyWindow() // AppKit leaves none, and the menu without its keys
	return a->runModal() == 1000
}

nsstr :: proc(s: string) -> ^NS.String {
	c := strings.clone_to_cstring(s, context.temp_allocator)
	return NS.String.stringWithUTF8String(c)
}

clipboard_get :: proc() -> string {
	if mac.headless do return test_clipboard
	s := NS.Pasteboard.generalPasteboard()->stringForType(NS.PasteboardTypeString)
	return s == nil ? "" : strings.clone(s->odinString(), context.temp_allocator)
}

clipboard_set :: proc(s: string) {
	if mac.headless {
		delete(test_clipboard)
		test_clipboard = strings.clone(s)
		return
	}
	pb := NS.Pasteboard.generalPasteboard()
	pb->clearContents()
	pb->setString(nsstr(s), NS.PasteboardTypeString)
}

choose_folder :: proc() -> string {
	if mac.headless do return ""
	p := NS.OpenPanel.openPanel()
	p->setCanChooseDirectories(true)
	p->setCanChooseFiles(true)
	defer win.window->makeKeyWindow()
	if p->runModal() != 1 do return ""
	return strings.clone(p->URL()->path()->odinString(), context.temp_allocator)
}

move_to_trash :: proc(path: string) -> bool {
	if h, there := remote(path); h != nil {
		_, err := call(h, "trash", there)
		return err == nil
	}
	if mac.headless do return os.rename(path, session_path(base_name(path))) == nil
	ok, _ := NS.FileManager.defaultManager()->trashItemAtURL(NS.URL.fileURLWithPath(nsstr(path)), nil)
	return bool(ok)
}

// --- the view: one class is content view, window delegate, app delegate and text input client

id :: NS.id
SEL :: ObjC.SEL

// What AppKit calls by itself (a new appearance, the emoji picker) comes without an event, and
// the loop goes on sleeping.
redraw :: proc() {
	win.redraw = true
	wake_main()
}

theme_follow :: proc() { // as the system has it now
	dark := strings.contains(win.window->effectiveAppearance()->name()->odinString(), "Dark")
	theme_set(dark, bool(NS.Workspace.sharedWorkspace()->accessibilityDisplayShouldIncreaseContrast()))
	for w in mac.windows do w.redraw = true
	wake_main()
}

make_view_class :: proc() -> ObjC.Class {
	cls := ObjC.objc_allocateClassPair(ObjC.objc_getClass("NSView"), "SlabView", 0)
	add :: proc(cls: ObjC.Class, name: cstring, imp: rawptr, types: cstring) {
		ObjC.class_addMethod(cls, ObjC.sel_registerName(name), auto_cast imp, types)
	}
	yes :: proc "c" (self: id, cmd: SEL) -> bool {return true}
	add(cls, "acceptsFirstResponder", rawptr(yes), "c@:")
	add(cls, "wantsUpdateLayer", rawptr(yes), "c@:")
	add(cls, "setFrameSize:", rawptr(proc "c" (self: id, cmd: SEL, size: CG.Size) {
		context = mac.ctx
		Super :: struct {receiver: id, class: ObjC.Class}
		s := Super{self, ObjC.objc_getClass("NSView")}
		(proc "c" (s: ^Super, cmd: SEL, size: CG.Size))(rawptr(ObjC.objc_msgSendSuper))(&s, cmd, size)
		w := window_of(self)
		if w == nil do return
		enter(w)
		fit_window()
		live := bool(win.view->inLiveResize())
		if !live {
			redraw()
			return
		}
		frame_build()
		gfx_present(true)
	}), "v@:{CGSize=dd}")
	add(cls, "scrollTick:", rawptr(scroll_tick), "v@:@")
	add(cls, "viewDidChangeBackingProperties", rawptr(proc "c" (self: id, cmd: SEL) {
		context = mac.ctx
		w := window_of(self)
		if w == nil do return
		enter(w)
		fit_window()
		redraw()
	}), "v@:")
	add(cls, "viewDidChangeEffectiveAppearance", rawptr(proc "c" (self: id, cmd: SEL) {
		context = mac.ctx
		w := window_of(self)
		if w == nil do return
		enter(w)
		theme_follow()
	}), "v@:")
	add(cls, "displayOptionsChanged:", rawptr(proc "c" (self: id, cmd: SEL, note: id) {
		context = mac.ctx
		enter(mac.front)
		if win.view != nil do theme_follow()
	}), "v@:@")
	menu_key :: proc "c" (self: id, cmd: SEL, item: ^NS.MenuItem) {
		context = mac.ctx
		enter(mac.front)
		handle_key(menu_keys[item->tag()])
		redraw()
	}
	add(cls, "menuCommand:", rawptr(proc "c" (self: id, cmd: SEL, item: ^NS.MenuItem) {
		context = mac.ctx
		enter(mac.front)
		command(Command(item->tag()))
		redraw()
	}), "v@:@")
	for name in ([]cstring{"menuKey:", "undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"}) do add(cls, name, rawptr(menu_key), "v@:@")
	add(cls, "validateMenuItem:", rawptr(proc "c" (self: id, cmd: SEL, item: ^NS.MenuItem) -> bool {
		enter(mac.front)
		if win.window == nil || !win.window->isKeyWindow() do return false // a panel is open
		context = mac.ctx
		if item->action() == intrinsics.objc_find_selector("menuCommand:") {
			c := Command(item->tag())
			if c == .Match_Case do item->setState(app.match_case ? 1 : 0)
			if c == .Auto_Updates do item->setState(updates_on() ? 1 : 0)
			if d := active_diff(); c == .Side_By_Side do item->setState(d != nil && diff_halves(d) ? 1 : 0)
			if st := app.git.status; st != nil && st.joining != .No {
				merge := st.joining == .Merge
				if c == .Commit do item->setTitle(slice.count_proc(st.changes[:], is_conflict) > 1 ? NS.AT("Resolve Conflicts") : slice.any_of_proc(st.changes[:], is_conflict) ? NS.AT("Resolve Conflict") : merge ? NS.AT("Finish Merge") : NS.AT("Continue Rebase"))
				if c == .Abort do item->setTitle(merge ? nsstr("Abort Merge…") : nsstr("Abort Rebase…"))
			} else {
				if c == .Commit do item->setTitle(NS.AT("Commit"))
				if c == .Abort do item->setTitle(nsstr("Abort Merge or Rebase…"))
			}
			return command(c, run = false)
		}
		k := menu_keys[item->tag()]
		if k.r == 'g' && .Ctrl not_in k.mods {
			diff := active_diff() != nil && !app.find_open
			if .Shift in k.mods do item->setTitle(diff ? NS.AT("Previous Change") : NS.AT("Find Previous"))
			else do item->setTitle(diff ? NS.AT("Next Change") : NS.AT("Find Next"))
		}
		if k.r == 'f' && .Shift not_in k.mods do item->setTitle(active_diff() != nil ? NS.AT("Find in Diff") : NS.AT("Find in File"))
		if k.r == 'w' && .Shift not_in k.mods do item->setTitle(len(app.tabs) > 0 ? NS.AT("Close Tab") : NS.AT("Close Window"))
		if k.r == 'b' do item->setTitle(app.side_hidden ? NS.AT("Show Sidebar") : NS.AT("Hide Sidebar"))
		return key_applies(k)
	}), "c@:@")
	add(cls, "menuPick:", rawptr(proc "c" (self: id, cmd: SEL, item: ^NS.MenuItem) {
		mac.menu_pick = int(item->tag())
	}), "v@:@")

	// window and app delegate
	add(cls, "windowShouldClose:", rawptr(proc "c" (self: id, cmd: SEL, sender: id) -> bool {
		context = mac.ctx
		if w := window_of(self); w != nil do w.close = true
		wake_main()
		return false
	}), "c@:@")
	add(cls, "windowDidBecomeKey:", rawptr(proc "c" (self: id, cmd: SEL, n: id) {
		context = mac.ctx
		w := window_of(self)
		if w == nil do return
		enter(w)
		if w != mac.front {
			window_active(w)
			windows_save()
		}
		if w.unseen do on_activate()
		redraw()
	}), "v@:@")
	add(cls, "applicationShouldTerminate:", rawptr(proc "c" (self: id, cmd: SEL, sender: id) -> uint {
		context = mac.ctx
		return app_shutdown() ? 1 : 0
	}), "Q@:@")
	add(cls, "applicationDidBecomeActive:", rawptr(proc "c" (self: id, cmd: SEL, n: id) {
		context = mac.ctx
		for w in mac.windows do w.unseen = true // those look when they get the keyboard
		enter(mac.front)
		on_activate()
		redraw()
	}), "v@:@")
	add(cls, "application:openURLs:", rawptr(proc "c" (self: id, cmd: SEL, app: id, urls: ^NS.Array) { // files, or ssh://
		context = mac.ctx
		enter(mac.front)
		for i in 0 ..< urls->count() {
			url := (^NS.URL)(urls->object(i))
			s := url->absoluteString()->odinString()
			path := url->path()->odinString() // without %20
			if strings.has_prefix(s, "ssh://") {
				host := s[6:]
				if slash := strings.index_byte(host, '/'); slash >= 0 do host = host[:slash]
				path = strings.concatenate({"ssh://", host, path}, context.temp_allocator)
			}
			open_path(path)
		}
		redraw()
	}), "v@:@@")

	// NSTextInputClient: what dead keys, accents and input methods need
	add(cls, "insertText:replacementRange:", rawptr(proc "c" (self: id, cmd: SEL, s: id, r: NS._NSRange) {
		context = mac.ctx
		w := window_of(self)
		if w == nil do return
		enter(w)
		set_marked("")
		insert_text(string_from_input(s))
		redraw()
	}), "v@:@{_NSRange=QQ}")
	add(cls, "setMarkedText:selectedRange:replacementRange:", rawptr(proc "c" (self: id, cmd: SEL, s: id, sel, r: NS._NSRange) {
		context = mac.ctx
		w := window_of(self)
		if w == nil do return
		enter(w)
		set_marked(string_from_input(s))
		redraw()
	}), "v@:@{_NSRange=QQ}{_NSRange=QQ}")
	add(cls, "unmarkText", rawptr(proc "c" (self: id, cmd: SEL) {
		context = mac.ctx
		w := window_of(self)
		if w == nil do return
		enter(w)
		if win.marked != "" do redraw()
		set_marked("")
	}), "v@:")
	add(cls, "hasMarkedText", rawptr(proc "c" (self: id, cmd: SEL) -> bool {
		w := window_of(self)
		return w != nil && w.marked != ""
	}), "c@:")
	add(cls, "markedRange", rawptr(proc "c" (self: id, cmd: SEL) -> NS._NSRange {
		w := window_of(self)
		if w == nil || w.marked == "" do return {NS.UInteger(max(int)), 0}
		return {0, NS.UInteger(len(w.marked))}
	}), "{_NSRange=QQ}@:")
	add(cls, "selectedRange", rawptr(proc "c" (self: id, cmd: SEL) -> NS._NSRange {return {0, 0}}), "{_NSRange=QQ}@:")
	add(cls, "doCommandBySelector:", rawptr(proc "c" (self: id, cmd, sel: SEL) {}), "v@::")
	add(cls, "validAttributesForMarkedText", rawptr(proc "c" (self: id, cmd: SEL) -> ^NS.Array {return NS.Array.array()}), "@@:")
	add(cls, "attributedSubstringForProposedRange:actualRange:", rawptr(proc "c" (self: id, cmd: SEL, r: NS._NSRange, a: rawptr) -> id {return nil}), "@@:{_NSRange=QQ}^{_NSRange=QQ}")
	add(cls, "characterIndexForPoint:", rawptr(proc "c" (self: id, cmd: SEL, p: CG.Point) -> uint {return 0}), "Q@:{CGPoint=dd}")
	add(cls, "firstRectForCharacterRange:actualRange:", rawptr(proc "c" (self: id, cmd: SEL, r: NS._NSRange, a: rawptr) -> CG.Rect {
		context = mac.ctx
		w := window_of(self)
		if w == nil do return {}
		enter(w)
		c := app.caret // where the candidate window goes
		return screen_rect(c)
	}), "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}")
	ObjC.class_addProtocol(cls, ObjC.objc_getProtocol("NSTextInputClient"))
	ObjC.objc_registerClassPair(cls)
	return cls
}

string_from_input :: proc(s: id) -> string { // NSString or NSAttributedString
	str := (^NS.String)(s)
	if bool(str->isKindOfClass(ObjC.objc_getClass("NSAttributedString"))) do str = (^NS.AttributedString)(s)->string()
	return strings.clone(str->odinString(), context.temp_allocator)
}

set_marked :: proc(s: string) {
	delete(win.marked)
	win.marked = strings.clone(s)
}

menu_keys: [dynamic]Key // of the items that stand for a key, by tag

// Every command is in the menu bar with its key, so it can be found there. The items press the key, or run a
// command that has none.
make_menu :: proc() {
	bar := NS.Menu.alloc()->init()
	item :: proc(m: ^NS.Menu, title: cstring, action: cstring, key: cstring, mods: Mods = {.Cmd}) -> ^NS.MenuItem {
		it := NS.MenuItem.alloc()->initWithTitle(NS.String.stringWithUTF8String(title), ObjC.sel_registerName(action), NS.String.stringWithUTF8String(key))
		f: NS.EventModifierFlags
		if .Cmd in mods do f += {.Command}
		if .Shift in mods do f += {.Shift}
		if .Ctrl in mods do f += {.Control}
		if .Alt in mods do f += {.Option}
		it->setKeyEquivalentModifierMask(f)
		m->addItem(it)
		return it
	}
	press :: proc(m: ^NS.Menu, title: cstring, key: cstring, mods: Mods = {.Cmd}, action: cstring = "menuKey:") {
		it := item(m, title, action, key, mods) // the standard actions also reach the fields of a panel
		if action == "menuKey:" do it->setTarget(NS.id(mac.menu_target))
		it->setTag(NS.Integer(len(menu_keys)))
		c := string(key)[0]
		append(&menu_keys, Key{code = c == '\t' ? KEY_TAB : 0xFFFF, r = rune(c), mods = mods})
	}
	run :: proc(m: ^NS.Menu, title: cstring, c: Command) {
		it := item(m, title, "menuCommand:", "")
		it->setTarget(NS.id(mac.menu_target))
		it->setTag(NS.Integer(c))
	}
	sub :: proc(bar: ^NS.Menu, title: cstring) -> ^NS.Menu {
		it := NS.MenuItem.alloc()->init()
		m := NS.Menu.alloc()->initWithTitle(NS.String.stringWithUTF8String(title))
		it->setSubmenu(m)
		bar->addItem(it)
		return m
	}
	line :: proc(m: ^NS.Menu) {m->addItem(NS.MenuItem.separatorItem())}
	m := sub(bar, "slab")
	item(m, "About slab", "orderFrontStandardAboutPanel:", "")
	run(m, "Check for Updates…", .Check_Updates)
	run(m, "Check Automatically", .Auto_Updates)
	line(m)
	item(m, "Hide slab", "hide:", "h")
	item(m, "Hide Others", "hideOtherApplications:", "h", {.Cmd, .Alt})
	item(m, "Show All", "unhideAllApplications:", "")
	line(m)
	item(m, "Quit slab", "terminate:", "q")
	m = sub(bar, "File")
	press(m, "New File…", "n")
	run(m, "New Folder…", .New_Folder)
	press(m, "Open…", "o")
	press(m, "Open Remote…", "o", {.Cmd, .Shift})
	line(m)
	press(m, "Save", "s")
	press(m, "Close Tab", "w")
	press(m, "Close Project", "w", {.Cmd, .Shift})
	run(m, "Close Other Tabs", .Close_Others)
	run(m, "Close All Tabs", .Close_All)
	press(m, "Reopen Closed Tab", "t", {.Cmd, .Shift})
	line(m)
	run(m, "Rename…", .Rename)
	run(m, "Move to Trash…", .Trash)
	run(m, "Reveal in Finder", .Reveal)
	m = sub(bar, "Edit")
	press(m, "Undo", "z", action = "undo:")
	press(m, "Redo", "z", {.Cmd, .Shift}, action = "redo:")
	line(m)
	press(m, "Cut", "x", action = "cut:")
	press(m, "Copy", "c", action = "copy:")
	press(m, "Paste", "v", action = "paste:")
	press(m, "Select All", "a", action = "selectAll:")
	line(m)
	press(m, "Toggle Comment", "/")
	line(m)
	press(m, "Find in File", "f")
	press(m, "Find Next", "g")
	press(m, "Find Previous", "g", {.Cmd, .Shift})
	run(m, "Replace", .Replace)
	run(m, "Replace All", .Replace_All)
	line(m)
	press(m, "Search in Files", "f", {.Cmd, .Shift})
	press(m, "Replace in Files", "h", {.Cmd, .Shift})
	run(m, "Replace All in Files…", .Replace_In_Files)
	line(m)
	run(m, "Match Case", .Match_Case)
	m = sub(bar, "View")
	press(m, "Files", "e", {.Cmd, .Shift})
	press(m, "Search", "f", {.Cmd, .Shift})
	press(m, "Source Control", "g", {.Ctrl, .Shift})
	press(m, "Hide Sidebar", "b")
	run(m, "Collapse All Folders", .Collapse_All)
	run(m, "Diff Side by Side", .Side_By_Side)
	line(m)
	press(m, "Zoom In", "+")
	press(m, "Zoom Out", "-")
	press(m, "Actual Size", "0")
	line(m)
	item(m, "Enter Full Screen", "toggleFullScreen:", "f", {.Cmd, .Ctrl})
	m = sub(bar, "Go")
	press(m, "Go to File…", "p")
	press(m, "Go to Line…", "g", {.Ctrl})
	press(m, "Switch Repository…", "r")
	press(m, "Switch Project…", "r", {.Ctrl})
	line(m)
	press(m, "Next Tab", "\t", {.Ctrl})
	press(m, "Previous Tab", "\t", {.Ctrl, .Shift})
	m = sub(bar, "Git")
	run(m, "Commit", .Commit)
	run(m, "Abort Merge or Rebase…", .Abort)
	run(m, "Sync Changes", .Sync)
	run(m, "Switch Branch…", .Branches)
	line(m)
	run(m, "Stage File", .Stage)
	run(m, "Unstage File", .Unstage)
	run(m, "Discard Changes in File…", .Discard)
	line(m)
	run(m, "Stage All", .Stage_All)
	run(m, "Unstage All", .Unstage_All)
	run(m, "Discard All Changes…", .Discard_All)
	line(m)
	run(m, "Fetch and Refresh", .Refresh)
	m = sub(bar, "Window")
	item(m, "Minimize", "performMiniaturize:", "m")
	item(m, "Zoom", "performZoom:", "")
	line(m)
	press(m, "Next Project", "`")
	press(m, "Previous Project", "`", {.Cmd, .Shift})
	// Shortcut 27 of the system settings is "Move focus to next window": a character, a key code and modifiers
	keys := intrinsics.objc_send(^NS.Dictionary, NS.UserDefaults.standardUserDefaults(), "persistentDomainForName:", NS.AT("com.apple.symbolichotkeys"))
	on := (^NS.Number)(intrinsics.objc_send(id, keys, "valueForKeyPath:", NS.AT("AppleSymbolicHotKeys.27.enabled")))
	key := (^NS.Array)(intrinsics.objc_send(id, keys, "valueForKeyPath:", NS.AT("AppleSymbolicHotKeys.27.value.parameters")))
	if on != nil && bool(on->boolValue()) && key != nil && key->count() == 3 {
		n: [3]int
		for &v, i in n do v = int((^NS.Number)(key->object(NS.UInteger(i)))->integerValue())
		mac.next_code, mac.next_mods = u16(n[1]), mods_from(transmute(NS.EventModifierFlags)n[2])
		if n[0] > ' ' && n[0] < 0x7f do for i in 1 ..= 2 { // shown as the user knows it
			it := m->itemAtIndex(m->numberOfItems() - NS.Integer(i))
			it->setKeyEquivalent(nsstr(fmt.tprintf("%c", rune(n[0]))))
			it->setKeyEquivalentModifierMask(transmute(NS.EventModifierFlags)n[2] + (i == 1 ? {.Shift} : {}))
		}
	}
	mac.app->setWindowsMenu(m)
	mac.app->setMainMenu(bar)
}

// Gives the window in hand a real one, not shown yet. The first is made while a thread still draws what will be in it.
window_make :: proc(early: ^thread.Thread = nil) {
	screen := NS.Screen.mainScreen()->visibleFrame()
	w := NS.Window.alloc()->initWithContentRect(screen, {.Titled, .Closable, .Miniaturizable, .Resizable, .FullSizeContentView}, .Buffered, false)
	w->setReleasedWhenClosed(false)
	w->setTitleVisibility(.Hidden)
	w->setTitlebarAppearsTransparent(true)
	w->setTabbingMode(.Disallowed)
	w->setMinSize({600, 400})
	w->setAcceptsMouseMovedEvents(true)
	view := (^NS.View)(ObjC.class_createInstance(mac.view_class, 0))->initWithFrame({{0, 0}, w->contentLayoutRect().size})
	if early != nil do thread.destroy(early) // waits for it

	if app.frame != "" do w->setFrameFromString(nsstr(app.frame))
	else if mac.front == win || mac.front.window == nil do w->setFrameUsingName_(NS.AT("slab"))
	else {
		f := mac.front.window->frame()
		f.origin.x += 24
		f.origin.y -= 24
		w->setFrame(f, false)
	}
	gfx.layer = CA.Layer.layer()
	gfx.layer->setOpaque(true)
	gfx.layer->setContentsGravity(CA.GravityTopLeft)
	view->setLayer(gfx.layer)
	view->setWantsLayer(true)
	w->setContentView(view)
	w->setDelegate((^NS.WindowDelegate)(view))
	win.window, win.view = w, view
	win.link = intrinsics.objc_send(^CA.DisplayLink, view, "displayLinkWithTarget:selector:", id(view), intrinsics.objc_find_selector("scrollTick:"))
	intrinsics.objc_send(nil, win.link, "retain")
	win.link->setPaused(true)
	win.link->addToRunLoop(NS.RunLoop.mainRunLoop(), NS.DefaultRunLoopMode)
	fit_window()
	w->makeFirstResponder(view)
	window_title()
	win.redraw = true
}

window_unmake :: proc() {
	if win.window == nil do return
	w, view := win.window, win.view
	win.window, win.view = nil, nil // from here on nothing it calls finds us
	win.link->invalidate()
	intrinsics.objc_send(nil, win.link, "release")
	w->setDelegate(nil)
	w->close()
	w->release()
	view->release()
	win.link, gfx.layer = nil, nil
}

window_title :: proc() { // it is only in the menu and in Mission Control, we draw our own
	if win.window != nil do win.window->setTitle(nsstr(project_name(app.root)))
}

window_draw :: proc() {
	win.redraw, win.ticked = false, false
	frame_build()
	gfx_present(false)
	switch win.show {
	case .No:
	case .Front:
		if win.window->isMiniaturized() do win.window->deminiaturize(nil)
		win.window->makeKeyAndOrderFront(nil)
	case .Behind:
		i, _ := slice.linear_search(mac.windows[:], win)
		under := i > 0 ? mac.windows[i - 1].window : nil
		win.window->orderWindow(.Below, under != nil ? under->windowNumber() : 0)
	}
	win.show = .No
	if win == mac.pointer do switch win.cursor {
	case .Arrow: NS.Cursor.arrowCursor()->set()
	case .IBeam: NS.Cursor.IBeamCursor()->set()
	case .Resize: NS.Cursor.resizeLeftRightCursor()->set()
	case .Resize_Down: NS.Cursor.resizeUpDownCursor()->set()
	}
}

main :: proc() {
	mac.ctx = context
	args := os.args[1:]
	script: string
	target: string
	updated: bool
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--script" && i + 1 < len(args) {
			script = args[i + 1]
			i += 1
		} else if args[i] == "--version" {
			NS.scoped_autoreleasepool()
			fmt.println(app_version())
			return
		} else if args[i] == "--updated" {
			updated = true
		} else if !strings.has_prefix(args[i], "-") {
			target = args[i]
		}
	}
	mac.headless = script != ""
	is_main = true

	{
		NS.scoped_autoreleasepool()
		gfx_init()
		mac.front = window_new()
		if mac.headless {
			app_init(target)
			test_run(script)
			return
		}
		// AppKit needs some 80 ms before it can show a window. Meanwhile this thread loads the project and
		// draws the first frame for the last window size, so all glyphs, icons and pages are ready.
		early := thread.create_and_start_with_data(&target, proc(target: rawptr) {
			NS.scoped_autoreleasepool()
			// the view tells about changes, but the first frame is drawn before there is one
			style := NS.UserDefaults.standardUserDefaults()->stringForKey(NS.AT("AppleInterfaceStyle"))
			theme_set(style != nil && style->odinString() == "Dark", bool(NS.Workspace.sharedWorkspace()->accessibilityDisplayShouldIncreaseContrast()))
			app_init((^string)(target)^)
			size: [2]f32
			if s, err := os.read_entire_file(session_path("size"), context.temp_allocator); err == nil {
				w, _, h := strings.partition(string(s), " ")
				size = {f32(parse_uint(w)), f32(parse_uint(h))}
			}
			if f := strings.fields(app.frame, context.temp_allocator); len(f) >= 4 do size = {f32(parse_uint(f[2])), f32(parse_uint(f[3]))}
			if size.x < 100 || size.y < 100 do size = {1440, 900}
			gfx_fit(size.x, size.y, 2)
			frame_build()
			if s := gfx_surface(); s != nil do gfx_draw_surface(s)
			free_all(context.temp_allocator)
		}, mac.ctx)

		mac.app = NS.Application.sharedApplication()
		mac.app->setActivationPolicy(.Regular)

		mac.view_class = make_view_class()
		window_make(early)
		mac.pointer = win
		mac.menu_target = (^NS.View)(ObjC.class_createInstance(mac.view_class, 0))->init()
		mac.app->setDelegate((^NS.ApplicationDelegate)(mac.menu_target))
		NS.Workspace.sharedWorkspace()->notificationCenter()->addObserver(id(mac.menu_target), intrinsics.objc_find_selector("displayOptionsChanged:"), NS.WorkspaceAccessibilityDisplayOptionsDidChangeNotification, nil)
		win.show = .Front
		window_draw()
		if t0 := os.get_env("SLAB_T0", context.temp_allocator); t0 != "" { // ./bench.sh
			intrinsics.objc_send(nil, CA_Transaction, "flush")
			fmt.eprintfln("%.1f %d %d", f64(time.to_unix_nanoseconds(time.now()) - i64(parse_uint(t0))) / 1e6, int(f32(gfx.px.x)/gfx.backing), int(f32(gfx.px.y)/gfx.backing))
		}
		make_menu()
		if updated do notify(fmt.tprintf("slab is now version %s", app_version()))
		mac.app->finishLaunching()
		mac.app->activate()
		windows_restore()
	}

	win.redraw = true
	forever := NS.Date.distantFuture()
	past := NS.Date.distantPast()
	for {
		window_use(mac.front)
		NS.scoped_autoreleasepool()
		until := forever
		first: time.Tick
		for w in mac.windows {
			if w.wake_at != {} && (first == {} || time.tick_diff(w.wake_at, first) > 0) do first = w.wake_at
		}
		if first != {} do until = NS.Date.dateWithTimeIntervalSinceNow(NS.TimeInterval(max(time.duration_seconds(time.tick_diff(time.tick_now(), first)), 0)))
		for w in mac.windows do if w.close || w.redraw && (!w.linked || w.ticked || w.show != .No) do until = past
		ev := mac.app->nextEventMatchingMask(NS.EventMaskAny, until, NS.DefaultRunLoopMode, true)
		for ev != nil {
			handle_event(ev)
			if mac.front.show == .Front do break // the next keys are for that one, once it is there
			ev = mac.app->nextEventMatchingMask(NS.EventMaskAny, past, NS.DefaultRunLoopMode, true)
		}
		for w in mac.windows do if w.wake_at != {} && time.tick_diff(w.wake_at, time.tick_now()) >= 0 {
			w.wake_at = {}
			w.redraw = true
		}
		apps_tick()
		for i := 0; i < len(mac.windows); i += 1 {
			w := mac.windows[i]
			enter(w)
			if w.close {
				w.close = false
				w.redraw = true
				if len(mac.windows) == 1 {
					if app_shutdown() do return
				} else if window_leave() {
					window_free(w)
					i -= 1
					continue
				}
			}
			if w.open_dialog {
				w.open_dialog = false
				input.down = false
				if p := choose_folder(); p != "" do open_path(p)
			}
			if w.window == nil do window_make()
			if w.redraw && (!w.linked || w.ticked || w.show != .No) do window_draw() // one that is covered gets no ticks
		}
		free_all(context.temp_allocator)
	}
}
