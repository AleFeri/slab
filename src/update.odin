package slab

// New versions, from the releases on GitHub. Asks for the latest one at most once a day, when slab comes to the front.
// Nothing is downloaded before a yes. The new app is checked next to the old one, and then takes its place in one step.

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import NS "vendor:darwin/AppKit"

foreign import System "system:System"
@(default_calling_convention = "c")
foreign System {
	renamex_np :: proc(from, to: cstring, flags: u32) -> i32 ---
}
RENAME_SWAP :: 2

APP_ID :: "local.slab"
LATEST :: "https://api.github.com/repos/mod1e97/slab/releases/latest"
DOWNLOADS :: "https://github.com/mod1e97/slab/releases/download/"
CHECK_EVERY :: 24*60*60

Update :: struct {
	version, url, digest: string, // one that can be had. "" when there is none
	busy:  bool, // looking or downloading
	asked: bool, // looking because of the menu: say so when there is nothing
	ask:   bool, // the question is next
	ready: bool, // downloaded and checked
	retry: time.Tick, // not before, after a failure
}
update: Update // one for all windows

app_version :: proc() -> string {
	v := NS.Bundle.mainBundle()->objectForInfoDictionaryKey(NS.AT("CFBundleShortVersionString"))
	return v == nil ? "" : strings.clone((^NS.String)(v)->odinString(), context.temp_allocator)
}

update_app :: proc() -> string { // slab.app, "" when it runs without one
	path := NS.Bundle.mainBundle()->bundlePath()->odinString()
	return strings.has_suffix(path, ".app") ? strings.clone(path, context.temp_allocator) : ""
}

update_dir :: proc(bundle: string) -> string { // on the same disk, or they could not be swapped
	return strings.concatenate({dir_name(bundle), "/.slab-update"}, context.temp_allocator)
}

newer :: proc(a, b: string) -> bool { // 1.10 is newer than 1.9
	a, b := a, b
	for a != "" || b != "" {
		x, _ := strings.split_iterator(&a, ".")
		y, _ := strings.split_iterator(&b, ".")
		n, _ := strconv.parse_int(x, 10)
		m, _ := strconv.parse_int(y, 10)
		if n != m do return n > m
	}
	return false
}

// The file "updates" in the session folder: when it last looked, or "off".
updates_file :: proc() -> string {
	data, _ := os.read_entire_file(session_path("updates"), context.temp_allocator)
	return string(data)
}

updates_on :: proc() -> bool {return updates_file() != "off"}

updates_switch :: proc() {
	_ = os.write_entire_file(session_path("updates"), transmute([]u8)string(updates_on() ? "off" : "0"))
	update_due()
}

update_due :: proc() { // slab came to the front
	u := &update
	if mac.headless || u.version != "" || !updates_on() do return
	if u.retry != {} && time.tick_diff(time.tick_now(), u.retry) > 0 do return
	last, _ := strconv.parse_i64(updates_file(), 10)
	if ago := time.to_unix_seconds(time.now()) - last; ago >= 0 && ago < CHECK_EVERY do return
	update_check()
}

update_check :: proc(asked := false) {
	u := &update
	if asked do u.asked = true
	if u.busy || update_app() == "" do return
	u.busy = true
	job_start(job_make(.Update, update_app()))
}

update_ask :: proc() {
	u := &update
	if u.busy || u.version == "" do return
	if !confirm(fmt.tprintf("slab %s is available", u.version), fmt.tprintf("You have %s. slab saves your files, updates itself and opens your projects again.", app_version()), "Update and Reopen") do return
	u.busy = true
	j := job_make(.Update, update_app())
	j.n = 1
	j.text, j.args = strings.clone(u.version), {strings.clone(u.url), strings.clone(u.digest)}
	job_start(j)
	for w in mac.windows do w.redraw = true // they all show it
}

// On a thread. Looks for the latest release, or with n = 1 downloads the one in text and args.
update_job :: proc(j: ^Job) {
	latest, downloads, proto := string(LATEST), string(DOWNLOADS), "=https"
	if d := os.get_env("SLAB_RELEASES", context.temp_allocator); d != "" { // a folder, for tests
		latest, downloads, proto = fmt.tprintf("file://%s/latest.json", d), fmt.tprintf("file://%s/", d), "=file"
	}
	curl :: proc(proto, url: string, more: ..string) -> (out, why: string) {
		cmd := make([dynamic]string, context.temp_allocator)
		append(&cmd, "/usr/bin/curl", "-qfsSL", "--proto", proto, "--proto-redir", "=https", "--connect-timeout", "10", "--max-time", "120", "--max-filesize", "100000000")
		append(&cmd, ..more)
		append(&cmd, "--", url)
		text, ok := run("/", cmd[:], with_stderr = true)
		if ok do return string(text), ""
		_, _, why = strings.partition(strings.trim_space(string(text)), ") ") // curl: (6) Could not resolve host
		return "", why == "" ? "the download failed" : why
	}

	if j.n == 0 {
		out: string
		out, j.message = curl(proto, latest)
		if j.message != "" do return
		release: struct {
			tag_name: string,
			assets: []struct {name, digest, browser_download_url: string},
		}
		j.message = "GitHub gave an unexpected answer"
		if json.unmarshal(transmute([]u8)out, &release) != nil do return
		j.text = strings.trim_prefix(release.tag_name, "v")
		if j.text == "" || strings.trim_left(j.text, "0123456789.") != "" do return
		for a in release.assets do if a.name == "slab.zip" && strings.has_prefix(a.browser_download_url, downloads) && strings.has_prefix(a.digest, "sha256:") {
			j.args = {a.browser_download_url, a.digest[7:]}
			j.ok, j.message = true, ""
		}
		return
	}

	dir := update_dir(j.repo)
	defer if !j.ok do os.remove_all(dir)
	if strings.contains(j.repo, "/AppTranslocation/") {
		j.message = "move slab to Applications first"
		return
	}
	os.remove_all(dir)
	if err := os.make_directory(dir); err != nil {
		j.message = fmt.aprintf("cannot write to the folder “%s”: %s", base_name(dir_name(j.repo)), error_text(err))
		return
	}
	zip := strings.concatenate({dir, "/slab.zip"})
	_, j.message = curl(proto, j.args[0], "-o", zip)
	if j.message != "" do return
	data, err := os.read_entire_file(zip, context.allocator)
	if err != nil {
		j.message = strings.clone(error_text(err))
		return
	}
	sum: [sha2.DIGEST_SIZE_256]u8
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data)
	sha2.final(&h, sum[:])
	if string(hex.encode(sum[:])) != j.args[1] {
		j.message = "the download is damaged"
		return
	}
	j.message = "the download is not a working slab"
	app := strings.concatenate({dir, "/slab.app"})
	if _, ok := run(dir, {"/usr/bin/ditto", "-x", "-k", zip, dir}); !ok do return
	if _, ok := run(dir, {"/usr/bin/codesign", "--verify", "--strict", "-R", `=identifier "` + APP_ID + `"`, app}); !ok do return
	version, ok := run(dir, {strings.concatenate({app, "/Contents/MacOS/slab"}), "--version"}) // it runs on this Mac
	if !ok || strings.trim_space(string(version)) != j.text do return
	j.ok, j.message = true, ""
}

update_finished :: proc(j: ^Job) {
	u := &update
	asked := u.asked
	u.busy, u.asked = false, false
	for w in mac.windows do w.redraw = true // they all show it
	if j.n == 1 {
		u.ready = j.ok
		if !j.ok do notify(fmt.tprintf("Could not update slab: %s", j.message), bad = true)
		return
	}
	if !j.ok {
		u.retry = time.tick_add(time.tick_now(), time.Hour)
		if asked do notify(fmt.tprintf("Could not look for a new version: %s", j.message), bad = true)
		return
	}
	if updates_on() do _ = os.write_entire_file(session_path("updates"), transmute([]u8)fmt.tprint(time.to_unix_seconds(time.now())))
	for s in ([]^string{&u.version, &u.url, &u.digest}) {
		delete(s^)
		s^ = ""
	}
	if newer(j.text, app_version()) {
		u.version, u.url, u.digest = strings.clone(j.text), strings.clone(j.args[0]), strings.clone(j.args[1])
		u.ask = asked
	} else if asked do notify(fmt.tprintf("slab %s is the newest version", app_version()))
}

// Puts the new app in the place of this one and opens it. When that does not work this one goes back and goes on.
// Returns true when this one has to quit: everything is saved, and the new one is reading it.
update_install :: proc() -> bool {
	update.ready = false
	bundle := update_app()
	dir := update_dir(bundle)
	defer os.remove_all(dir)
	if !app_shutdown() do return false
	old := strings.clone_to_cstring(bundle, context.temp_allocator)
	new := strings.clone_to_cstring(strings.concatenate({dir, "/slab.app"}, context.temp_allocator), context.temp_allocator)
	if renamex_np(new, old, RENAME_SWAP) != 0 {
		notify("Could not update slab: macOS did not let it replace the app", bad = true)
		return false
	}
	if mac.headless do return false
	state := fmt.tprintf("SLAB_STATE=%s", mac.state_dir) // open does not pass the environment on
	if out, ok := run("/", {"/usr/bin/open", "-n", "--env", state, bundle, "--args", "--updated"}, with_stderr = true); !ok {
		renamex_np(new, old, RENAME_SWAP)
		notify("Could not update slab: the new version does not open", bad = true, more = string(out))
		return false
	}
	return true
}
