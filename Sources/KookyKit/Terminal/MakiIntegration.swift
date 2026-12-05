import Foundation

extension KookyShellIntegration {
    // MARK: - Maki (Lua, not hooks)

    /// Maki drops `LUA_INIT` and reads no environment from inside its sandbox,
    /// so kooky talks to it through two files beside its `init.lua`:
    ///
    /// - `kooky_pending-<surface>.txt` — written by the wrapper right before
    ///   maki starts (surface id, then hook path), read once and deleted by
    ///   `kooky_maki.lua`. One file per tab, so two tabs started together
    ///   cannot read each other's handoff.
    /// - `<app support>/maki/<surface-id>` — the module reads the session id
    ///   from its `tool.*.input` layer and rewrites `<surface> <session>`;
    ///   each tab's `WorkspaceStore` reads its own file.
    ///
    /// The module and its `plugin.toml` are written under
    /// `$XDG_CONFIG_HOME/maki` (or `~/.config/maki`), with one require line
    /// in `init.lua` the user's own lines are untouched by.
    static var makiConfigDirectory: String {
        let base: URL
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        }
        return base.appendingPathComponent("maki").path
    }

    /// Maki loads a plugin's `plugin.toml` (its grants) only from the folder
    /// that holds the module, so the module keeps its own: kooky writes
    /// `lua/kooky_maki.lua` next to `lua/plugin.toml`, and neither asks the
    /// user's global `plugin.toml` for anything — that manifest is theirs.
    static var makiModuleDirectory: String { makiConfigDirectory + "/lua" }

    static var makiModulePath: String { makiModuleDirectory + "/kooky_maki.lua" }

    static var makiPluginManifestPath: String { makiModuleDirectory + "/plugin.toml" }

    /// One handoff file per tab. The module opens exactly this name, so a
    /// second tab's launch cannot overwrite or be read as this one.
    static func makiPendingPath(forSurfaceId surfaceId: String) -> String {
        makiConfigDirectory + "/kooky_pending-" + surfaceId + ".txt"
    }

    /// Directory of per-surface report files the module writes
    /// (`<surface-uuid> <session-id>`), read back by `WorkspaceStore`.
    static var makiReportsDirectory: String { kookyAppSupport("maki", isDirectory: true).path }

    /// Per-surface report file (`<surface-uuid> <session-id>`), written by
    /// the module, read back by `WorkspaceStore`. It lives in kooky's own
    /// support directory rather than in maki's config: kooky reads and clears
    /// it while maki runs, and a maki whose config dir is root-owned or
    /// shared must not be able to strand a stale id there.
    static func makiReportPath(forSurfaceId surfaceId: String) -> String {
        makiReportsDirectory + "/" + surfaceId
    }

    /// Three lines — surface id, hook path, report path — which is all the
    /// module needs and all maki's sandbox can read (`maki.fs.read`, not
    /// `dofile`). Plain text also keeps the wrapper's `printf` trivial.
    ///
    /// `cfg` is maki's config dir: the handoff sits beside the `init.lua` the
    /// module is required from, and the module has to be able to find it
    /// before it knows anything else.
    static func makiPendingScript(surfaceId: String, hookBin: String, reportPath: String) -> String {
        surfaceId + "\n" + hookBin + "\n" + reportPath + "\n"
    }

    /// Installs the module, its own manifest, and kooky's one line in maki's
    /// `init.lua`. Re-running on upgrade replaces every piece in place; the
    /// user's `init.lua` lines and `plugin.toml` are left exactly as written.
    static func installMakiModule() {
        let config = URL(fileURLWithPath: makiConfigDirectory, isDirectory: true)
        let moduleDir = URL(fileURLWithPath: makiModuleDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: moduleDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            atPath: makiReportsDirectory, withIntermediateDirectories: true
        )
        if let existing = try? String(contentsOfFile: makiModulePath, encoding: .utf8),
           existing != makiModuleScript,
           !existing.contains(managedFileMarker) {
            return
        }
        try? makiModuleScript.write(toFile: makiModulePath, atomically: true, encoding: .utf8)
        writeManagedFile(at: makiPluginManifestPath, contents: makiPluginManifestScript)

        let initURL = config.appendingPathComponent("init.lua")
        let previous = (try? String(contentsOf: initURL, encoding: .utf8)) ?? ""
        // Every form kooky has ever written for this module comes out — the
        // fenced block of the newest builds, and the bare require lines
        // older ones added one per launch — and exactly one fenced block goes
        // back. A second loader reads the launch's handoff and deletes it
        // before the first can, and then nothing reports.
        let begin = "-- kooky-managed-do-not-edit: maki module"
        let moduleRequire = #"pcall(require, "kooky_maki")"#
        var kept: [String] = []
        var atStart = true
        for line in previous.components(separatedBy: "\n") {
            if atStart, (line.isEmpty || line.hasPrefix(begin) || line.trimmingCharacters(in: .whitespaces) == moduleRequire) {
                continue
            }
            atStart = false
            if line.hasPrefix(begin) || line.trimmingCharacters(in: .whitespaces) == moduleRequire { continue }
            kept.append(line)
        }
        while kept.last?.isEmpty == true { kept.removeLast() }
        if !kept.isEmpty { kept.append("") }
        kept.append(begin)
        kept.append(moduleRequire)
        let updated = kept.joined(separator: "\n") + "\n"
        guard updated != previous else { return }
        try? updated.write(to: initURL, atomically: true, encoding: .utf8)
    }

    /// The module's grants, written beside it. A manifest that exists grants
    /// exactly these and nothing else: reading the handoff and the prompt,
    /// rewriting the report, submitting an Ask prompt, and pinging KookyHook.
    static let makiPluginManifestScript = """
    \(managedFileMarker)
    # Written by kooky for its maki module next to this file. Deleting it
    # revokes the module's access; kooky writes it again on launch.
    [permissions]
    fs_read = true
    fs_write = true
    agent = true
    run = true
    """

    /// The module: reads the launch's handoff once, then reports the session
    /// id from `TurnStart` and `TurnEnd`. `TurnStart` fires the moment a
    /// prompt is submitted — before the first model call — so a turn that is
    /// still running when the user quits has already named its session;
    /// `TurnEnd` re-reports it for a reply that opened no turn, and the tool
    /// layer for one killed mid-tool. Every one carries `data.session_id`,
    /// which is what a restored tab resumes with. `maki.session.current()` is
    /// not readable while a plugin loads, only from a callback, so nothing is
    /// reported at load time.
    static let makiModuleScript = """
    -- \(managedFileMarker)
    -- Installed by kooky for the maki tab that started this session. Safe to
    -- delete; kooky reinstalls it on launch.
    local ok, cfg = pcall(maki.env.config_dir)
    if not ok or not cfg then return {} end
    local read, write = maki.fs and maki.fs.read, maki.fs and maki.fs.write
    if not read or not write then return {} end

    -- Four lines — surface id, hook path, report path, title flag — plain
    -- text, because nothing in this sandbox loads a chunk from a file. The
    -- wrapper names the file after the surface. Listing the directory and
    -- taking the first `kooky_pending-*.txt` is what let two launches read
    -- each other's handoff, so a candidate only counts when its name is the
    -- surface on its own first line. An older wrapper writes three lines, so
    -- the flag is optional.
    -- Split on byte 10. A backslash-n written in this string is a Swift
    -- escape, so the Lua on disk would hold a real line break inside the
    -- quotes and fail to load.
    local function lines_of(text)
      local lines, start = {}, 1
      for i = 1, #text + 1 do
        if i > #text or text:byte(i) == 10 then
          local line = text:sub(start, i - 1)
          if line:byte(-1) == 13 then line = line:sub(1, -2) end
          if line ~= "" then lines[#lines + 1] = line end
          start = i + 1
        end
      end
      return lines
    end
    local listed = maki.fs.dir and maki.fs.dir(cfg)
    local surface, hook, report, titles = nil, nil, nil, false
    if type(listed) == "table" then
      for _, entry in ipairs(listed) do
        local name = type(entry) == "table" and entry[1] or nil
        if type(name) == "string" and name:sub(1, 14) == "kooky_pending-" and name:sub(-4) == ".txt" then
          local path = cfg .. "/" .. name
          local loaded, text = pcall(read, path)
          local lines = loaded and type(text) == "string" and lines_of(text) or {}
          if name == "kooky_pending-" .. (lines[1] or "") .. ".txt" and lines[2] and lines[3] then
            surface, hook, report = lines[1], lines[2], lines[3]
            titles = lines[4] == "titles"
            pcall(maki.fs.rm, path, { force = true })
            break
          end
        end
      end
    end
    if not surface or not hook or not report then return {} end
    -- `report` is kooky's own path, handed over above: maki may not be
    -- allowed to write under its config dir, and the file belongs to kooky.
    local session, reported = nil, nil
    local status, statusReport, lastTitle, lastNamed = nil, nil, nil, nil

    -- The Ask prompt, if the launch carried one: sent once, on the first tool
    -- call of the turn. Earlier than that and maki may still be opening the
    -- session; later than the first call and the model has already answered
    -- without it.
    local promptFile = cfg .. "/kooky_prompt.txt"
    local prompt = nil
    do
      local okPrompt, text = pcall(read, promptFile)
      if okPrompt and type(text) == "string" and text ~= "" then prompt = text end
    end

    -- `jobstart` outside a tool call only runs under the plugin scope; one
    -- ping is one short process, and kooky ignores a verb it cannot parse.
    -- It needs the `run` grant, which the manifest beside this module grants.
    -- argv follows KookyHook's layouts exactly: the surface is NOT an
    -- argument (the hook reads `KOOKY_SURFACE_ID`, which `jobstart` inherits),
    -- so `conversation` carries its id as argv[3].
    -- `jobstart` outside a tool call only runs under the plugin scope; one
    -- ping is one short process. A lifecycle state (`running`, `attention`)
    -- rides argv[2] the way every other agent's hook sends it – no fourth
    -- word, so it cannot be mistaken for a conversation id. A `conversation`
    -- ping carries its id at argv[3]; an empty id is not sent, because kooky
    -- would read it as a blank one.
    local function tell(kind, ...)
      if not (maki.fn and maki.fn.jobstart) then return end
      local argv = { hook, "maki", kind }
      if kind == "conversation" then
        local id = ...
        if type(id) ~= "string" or id == "" then return end
        argv[#argv + 1] = id
      elseif kind == "tool" then
        -- KookyHook's layout, argv[3] on: phase, toolCallId, toolName,
        -- identifier, and ok|fail on a post. A blank name is not a call.
        local phase, toolId, toolName, identifier, outcome = ...
        if type(toolName) ~= "string" or toolName == "" then return end
        if phase ~= "pre" and phase ~= "post" then return end
        argv[#argv + 1] = phase
        argv[#argv + 1] = type(toolId) == "string" and toolId or ""
        argv[#argv + 1] = toolName
        argv[#argv + 1] = type(identifier) == "string" and identifier or ""
        if phase == "post" then argv[#argv + 1] = outcome == "fail" and "fail" or "ok" end
      end
      pcall(maki.fn.jobstart, argv, { scope = "plugin" })
    end
    -- Kooky reads the last line per file; a rewrite instead of an append
    -- keeps it to one value per tab and needs no locking. One write per
    -- change, so a streaming turn is not re-read every frame.
    local function flush(path, value)
      pcall(write, path, value .. string.char(10))
    end

    -- A turn names its session the moment its prompt is submitted: waiting
    -- for the first tool call or the end of the turn leaves a kill mid-turn
    -- with nothing on disk. The id is what a kooky restart resumes with, so
    -- it has to be there before the user quits.
    -- Returns whether it saw a turn edge, which a running dot needs to keep
    -- beating *after* the edge (see the heartbeat below).
    -- The id's capture: the turn events below are the fast path, but they
    -- come from `maki-ui` only — under ACP the host runs its own loop and
    -- dispatches no turn events at all, so a tab in that mode would never
    -- write the id it resumes with. A 2s loop that reads the current session
    -- covers that (and every other driver without turn events) without
    -- depending on any event the host may or may not fire. It writes once:
    -- `on_turn` reports only when the id changed.
    local function on_turn(ev)
      local id = type(ev) == "table" and ev.data and ev.data.session_id or nil
      if type(id) == "string" and id ~= "" then session = id end
      if session and session ~= reported then
        reported = session
        flush(report, session)
        tell("conversation", session)
      end
      return id ~= nil
    end
    local function poll_session()
      if session then return end
      local okCur, current = pcall(maki.session.current)
      if okCur and type(current) == "string" and current ~= "" then session = current end
      on_turn(nil)
    end
    if maki.async and maki.async.spawn then
      maki.async.spawn(function()
        while true do
          maki.async.sleep(2000)
          poll_session()
        end
      end)
    end

    -- Follow oh-my-pi: the terminal title is the session's name, and an
    -- empty title hands the window title back on exit. The activity mark is
    -- not drawn here: kooky's tab pill renders it from the lifecycle events
    -- below, so a renamed tab keeps its spinner instead of losing it to the
    -- rename.
    local title = nil
    local function set_title()
      local next = titles and lastNamed or nil
      if next == title then return end
      title = next
      if maki.ui and maki.ui.set_window_title then
        pcall(maki.ui.set_window_title, next or "")
      end
    end

    -- The dot's two owners, in order: a turn edge says the dot is up, and
    -- `needs_input` says it is a question. Both write the status file, which
    -- is this tab's only channel once a kooky restart sits between them.
    -- `working` never does — maki counts background tasks in other tabs and a
    -- mailbox backlog as working, so a quiet session would spin forever — and
    -- `idle` never does either: a fresh session reports it before its first
    -- `TurnStart`, and taking it here would clear a turn that is running.
    local function raise_question()
      if not statusReport then
        statusReport = report .. ".state"
        -- A status outlives the app that wrote it; a fresh launch must
        -- not start from the previous one's.
        pcall(write, statusReport, "needs_input" .. string.char(10))
      else
        flush(statusReport, "needs_input")
      end
    end

    -- The next turn answers the question the last one left. `TurnStart`
    -- moves the dot through the socket, but the status file is what the
    -- monitor polls, and a `needs_input` left in it is re-applied on every
    -- poll — including the one `running` itself restarts — so the `?` would
    -- cover a turn that is running. Removing it leaves the file carrying a
    -- question only; a missing file moves nothing.
    local function clear_question()
      if not statusReport then statusReport = report .. ".state" end
      pcall(maki.fs.rm, statusReport, { force = true })
    end

    -- A turn's edges are not the only thing that keeps its dot up: a fresh
    -- kooky reopens a tab whose turn was already started, and sees `running`
    -- only if the state is sent again. `maki.async.spawn` is the repeating
    -- timer the host offers — it outlives the callback that started it, so
    -- the turn keeps beating after `TurnStart` returns. Re-sending `running`
    -- for a state the tab already shows costs one ignored event; the loop is
    -- stopped whenever a turn ends, so a quiet tab pings nothing.
    --
    -- `TurnEnd` is the only stop on the event path and it does not fire under
    -- ACP, which would leave the dot beating forever. The session's own
    -- status is the second stop: `idle` there means no turn is running, so
    -- the beat has nothing left to say. `SessionStatusChanged` is not a turn
    -- event, so it keeps arriving in every driver.
    local beatLoop = nil
    local stopped = false
    local function stop_beat()
      stopped = true
      if beatLoop then
        pcall(function() beatLoop:cancel() end)
        beatLoop = nil
      end
    end
    local function start_beat()
      if beatLoop or not (maki.async and maki.async.spawn) then return end
      stopped = false
      beatLoop = maki.async.spawn(function()
        while true do
          maki.async.sleep(2000)
          if stopped then break end
          tell("running")
        end
      end)
    end

    pcall(maki.api.create_autocmd, "Turn" .. "Start", { callback = function(ev)
      on_turn(ev)
      tell("running")
      clear_question()
      start_beat()
    end })

    -- A finished turn names its session even when it called no tool, and its
    -- dot moves to `attention` — the reply is waiting to be read. Written to
    -- the status file as well as sent over the socket: a kooky that was
    -- restarting when the turn ended has no socket to hear it, and would
    -- reopen the tab as a session that is somehow still working.
    pcall(maki.api.create_autocmd, "Turn" .. "End", { callback = function(ev)
      on_turn(ev)
      tell("attention")
      stop_beat()
      raise_question()
    end })

    -- Maki's own status (`working`, `idle`, `needs_input`). `working` never
    -- travels — it counts background work in other tabs — but `idle` does:
    -- under ACP `TurnEnd` never arrives, so this is what stops the beat.
    -- A question travels too. The title rides along and is applied only when
    -- one is present; neither signal waits for it.
    pcall(maki.api.create_autocmd, "Session" .. "StatusChanged", {
      callback = function(ev)
        local data = type(ev) == "table" and ev.data or nil
        if type(data) ~= "table" then return end
        local named = type(data.title) == "string" and data.title ~= "" and data.title or nil
        lastNamed = named
        -- Neither signal needs a title. A session restored from history has
        -- none until it is renamed, and returning on that first would drop
        -- both: under ACP this idle is the only thing that stops the beat,
        -- and a question asked before the first rename would never show.
        -- A question stops the beat too. It lands mid-turn, and the beat
        -- keeps pinging `running` until the turn ends — each ping answers
        -- the question, and the status file, still `needs_input`, raises it
        -- again on the next poll. One question, one notification.
        if data.status == "idle" or data.status == "needs_input" then stop_beat() end
        if data.status == "needs_input" then raise_question() end
        if not named then return end
        if data.status ~= status then
          status = data.status
        end
      end,
    })

    -- `/rename` and title auto-generation land here, not in the status event.
    pcall(maki.api.create_autocmd, "Session" .. "TitleChanged", {
      callback = function(ev)
        local data = type(ev) == "table" and ev.data or nil
        if type(data) ~= "table" then return end
        local named = type(data.title) == "string" and data.title ~= "" and data.title or nil
        lastNamed = named
        set_title()
      end,
    })

    pcall(maki.api.create_autocmd, "Mode" .. "Changed", { callback = set_title })

    -- The "what" the pill shows next to the tool name. Maki's args use
    -- `path` (read/edit/write); bash shows the short `description` the model
    -- names the call with ("类型检查并跑属性测试"), falling back to `command`
    -- when that is blank or just the command itself — the same rule maki's
    -- own header uses. An unknown tool falls back to the first non-empty
    -- string arg, keys sorted so the pick is stable.
    local function tool_identifier(tool, input)
      if type(input) ~= "table" then return "" end
      local function str(key)
        local v = input[key]
        return type(v) == "string" and v ~= "" and v or nil
      end
      if tool == "bash" then
        local named = str("description")
        if named and named ~= str("command") then return named end
        return str("command") or ""
      end
      if tool == "read" or tool == "edit" or tool == "write" or tool == "multiedit" then
        return str("path") or str("file_path") or ""
      end
      if tool == "glob" then return str("pattern") or str("path") or "" end
      if tool == "grep" then return str("pattern") or "" end
      if tool == "webfetch" then return str("url") or "" end
      if tool == "websearch" then return str("query") or "" end
      if tool == "task" then return str("description") or str("prompt") or "" end
      local keys = {}
      for k, v in pairs(input) do
        if type(v) == "string" and v ~= "" then keys[#keys + 1] = k end
      end
      table.sort(keys)
      return keys[1] and input[keys[1]] or ""
    end

    local function report_tool(phase, ctx, input, outcome)
      if type(ctx) ~= "table" then return end
      local tool = type(ctx.tool) == "string" and ctx.tool or ""
      if tool == "" then return end
      tell("tool", phase, ctx.tool_id, tool, tool_identifier(tool, input), outcome)
    end

    maki.api.set_slot("tool.*.input", function(prev, value, ctx)
      local attrs = type(ctx) == "table" and ctx or {}
      if attrs.session and attrs.session ~= "" then session = attrs.session end
      poll_session()
      if titles then set_title() end
      if prompt then
        local text = prompt
        prompt = nil
        pcall(maki.fs.rm, promptFile, { force = true })
        pcall(maki.session.prompt, text)
      end
      -- Fires before the call runs, so the pill can show it while it runs.
      report_tool("pre", attrs, value, nil)
      return prev(value, ctx)
    end)
    -- The call's end. A background task fires this twice: once with
    -- `ctx.receipt` when it moves out, and again with the result. The
    -- receipt is not the end, and posting it would freeze the pill on a
    -- call that is still running.
    maki.api.set_slot("tool.*.output", function(prev, value, ctx)
      local attrs = type(ctx) == "table" and ctx or {}
      if not attrs.receipt then
        local failed = type(value) == "table" and value.is_error or false
        report_tool("post", attrs, attrs.input, failed and "fail" or "ok")
      end
      return prev(value, ctx)
    end)
    -- No `tell("running")` here. A resumed session is idle until its first
    -- turn, and maki only fires `SessionStatusChanged` on a change — its
    -- runtime starts at idle, so that event never comes. Reporting running
    -- at load would leave the tab's dot spinning with nothing to stop it.
    return {}
    """


    /// Maki speaks Lua, not JSON hooks, so everything beyond the bracket
    /// wrapper's running/ended arrives through `kooky_maki.lua`, which kooky
    /// installs under maki's config `lua/` and loads from one managed line in
    /// `init.lua`. The launch's surface id, hook path and report path go out
    /// as `kooky_pending.txt` (the sandbox cannot read the environment), and
    /// the module deletes that file after reading it. A maki started outside
    /// kooky never writes the file, so the module returns immediately.
    ///
    /// A restored tab is relaunched as `-r <id>`, which continues that
    /// transcript in place: the id kooky recorded keeps naming the session,
    /// so the next launch resumes the same conversation. The rewritten
    /// invocation carries the user's first prompt in `KOOKY_PROMPT` (Ask,
    /// and any bare `maki "…"` launch), which the installed module submits
    /// one turn's worth in. An Ask pick at a maki shell prompt passes the prompt
    /// positionally instead, which would become the session's system prompt —
    /// that is captured verbatim and moved into `KOOKY_PROMPT` too. Sessions
    /// are filed under their starting cwd, so the rewritten run `cd`s to the
    /// recorded directory: reopened from a different tab cwd (a restored
    /// worktree, a right-click Ask) the resume would otherwise fail to find
    /// the id. Only flags up to the first operand are inspected — a prompt
    /// that itself spells `-c` is argv content, not an option.
    static let makiWrapperScript = """
    \(wrapperPreamble(binary: "maki"))

    \(agentEntryGuards)

    if [[ -z "$KOOKY_SURFACE_ID" && -z "$KOOKY_AGENT_MARKERS" ]]; then
        exec "$real" "$@"
    fi
    # Maki's Lua sandbox reads no environment (and drops LUA_INIT), so this
    # launch's tab identity travels as a file beside its init.lua; the module
    # kooky installs reads it once and deletes it. Single quotes are enough:
    # both values are kooky's own (a session UUID and a path) and neither can
    # `%s` stays one percent. This string is written to disk as the wrapper
    # and nothing runs it through `String(format:)` or a plist, so doubling
    # the percent would make bash print a literal "%s". Four echoes: each
    # value is one line, and this source spells no backslash-n for the Swift
    # string to turn into a real line break. The values are a session UUID
    # and two paths, so none starts with a dash or holds a newline; the
    # fourth line is the fixed word `titles`, which tells the module (newer
    # than this wrapper, or not) to own the terminal title for this tab.
    _kooky_cfg="${XDG_CONFIG_HOME:-${HOME}/.config}/maki"
    _kooky_reports="${KOOKY_MAKI_REPORTS:-$HOME/Library/Application Support/kooky/maki}"
    if mkdir -p "${_kooky_cfg}" "${_kooky_reports}" 2>/dev/null; then
        _kooky_pending="${_kooky_cfg}/kooky_pending-${KOOKY_SURFACE_ID}.txt"
        echo "$KOOKY_SURFACE_ID" > "${_kooky_pending}"
        echo "$KOOKY_HOOK_BIN" >> "${_kooky_pending}"
        echo "${_kooky_reports}/${KOOKY_SURFACE_ID}" >> "${_kooky_pending}"
        echo "titles" >> "${_kooky_pending}"
    fi
    unset _kooky_reports
    # No `running` here. A restored session is idle, and maki only reports a
    # status when it changes, so nothing would ever clear this one — the tab's
    # dot would spin on a session that is sitting quiet. `TurnStart` is what
    # lights it, and that only fires for a turn that actually starts.

    declare -a _kooky_argv=()
    _kooky_resume=""
    _kooky_cwd=""
    _kooky_prompt=""
    _kooky_options=1
    while [[ $# -gt 0 ]]; do
        if [[ ${_kooky_options} -eq 0 ]]; then
            if [[ -z "${_kooky_prompt}" ]]; then _kooky_prompt="$1"; fi
        elif [[ "$1" == "--" ]]; then
            _kooky_options=0
        elif [[ "$1" == "--resume" || "$1" == "--session" || "$1" == "-s" || "$1" == "-r" ]]; then
            # Both words are consumed here: the flag and the id it names.
            if [[ $# -gt 1 ]]; then
                _kooky_resume="$2"
                shift
            fi
        elif [[ "$1" == --resume=* || "$1" == --session=* ]]; then
            _kooky_resume="${1#*=}"
        elif [[ "$1" == "--cwd" ]]; then
            shift
            if [[ $# -gt 0 ]]; then _kooky_cwd="$1"; fi
        elif [[ "$1" == --cwd=* ]]; then
            _kooky_cwd="${1#*=}"
        elif [[ "$1" == "-" || "$1" != -* ]]; then
            _kooky_options=0
            if [[ -z "${_kooky_prompt}" ]]; then _kooky_prompt="$1"; fi
        else
            _kooky_argv+=("$1")
        fi
        shift
    done
    if [[ -n "${_kooky_resume}" && ( "${_kooky_resume}" == */* || "${_kooky_resume}" == *.jsonl ) ]]; then
        _kooky_resume="${_kooky_resume##*/}"
        _kooky_resume="${_kooky_resume%%.jsonl}"
    fi
    # A restored tab relaunches with `-r <id>` from the template's resume
    # strategy, so the argv already names the session; nothing here asks kooky
    # which one that was. The recorded id is what produced this argv.
    # `-r <id>` finds the transcript by filename, not by the directory the
    # process is in (verified: launching from anywhere else still opens that
    # session). The probe only confirms the file exists, so a stale id fails
    # here instead of becoming maki's "not found" screen. `_kooky_cwd` stays
    # the launch directory maki's own argument parser asked for — it is not
    # the sessions folder.
    _kooky_sessions="${MAKI_STATE_DIR:-${HOME}/.local/state}/maki/sessions"
    if [[ -n "${_kooky_resume}" ]]; then
        _kooky_found=""
        for _kooky_probe in "${_kooky_sessions}" "${HOME}/.local/state/maki/sessions" \
            "${XDG_CONFIG_HOME:-${HOME}/.config}/maki/sessions"; do
            if [[ -f "${_kooky_probe}/${_kooky_resume}.jsonl" ]]; then
                _kooky_found=1
                _kooky_sessions="${_kooky_probe}"
                break
            fi
        done
        if [[ -z "${_kooky_found}" ]]; then
            # The transcript this tab was restored with is gone. Start fresh
            # rather than handing maki an id it cannot open. The stale id
            # stays recorded: an empty `conversation` report is what every
            # other agent ignores, and clearing it here would be a maki-only
            # meaning for the same verb.
            _kooky_resume=""
        fi
        unset _kooky_probe _kooky_found
    fi
    # A session another maki still holds open cannot be continued here: the
    # claim is a flock on `sessions/locks/<id>`, and maki refuses a second
    # writer rather than serialising them — the usual holder is an editor's
    # ACP session. That is a failure of THIS restore, not an invitation to
    # start over: say so and exit, so the tab keeps the id it was restored
    # with instead of silently swapping the conversation for an empty one.
    # Perl's `flock` is the same syscall maki takes, so a held lock fails here
    # too.
    if [[ -n "${_kooky_resume}" && -e "${_kooky_sessions}/locks/${_kooky_resume}" ]]; then
        if command -v perl >/dev/null 2>&1 \
            && ! perl -e 'exit 0 if flock(STDIN, 2 | 4); exit 1' \
                < "${_kooky_sessions}/locks/${_kooky_resume}" 2>/dev/null; then
            printf '\n  maki session %s is locked by another process; this tab is showing a fresh conversation.\n  Close that one and reopen this session, or keep using the new one.\n\n' \
                "${_kooky_resume}" >&2
            # Not fatal: the tab opens a new conversation of its own, so the
            # user is never left without a working maki. The resumed id is
            # dropped, which is why the tab that does come up is empty —
            # previously it showed exactly that with no reason on screen.
            _kooky_argv=()
            \(agentMarkerCommand(slug: "maki", event: .ended))
            if [[ -n "$KOOKY_SURFACE_ID" && -n "$KOOKY_HOOK_BIN" ]]; then
                "$KOOKY_HOOK_BIN" maki ended 2>/dev/null
            fi
            exit 1
        fi
    fi
    # A caller that already asked for this id keeps its own flags; only a tab
    # relaunched bare gets the resume appended. Plain `-r`: it continues that
    # transcript IN PLACE (verified — the file keeps growing under the same
    # id), so the id kooky records stays the one the next launch resumes.
    # Branching the session instead would mint a new id every launch, and the
    # recorded one would name the shell of the previous launch.
    _kooky_launch="${_kooky_argv[*]}"
    # One `[[ ]]`: on bash 3.2 the `]]` ends the test, so a following
    # `! ( ... == ... )` is executed as a command and prints
    # ": command not found" when maki exits.
    if [[ -n "${_kooky_resume}" && "${_kooky_launch}" != *" ${_kooky_resume} "* \
        && "${_kooky_launch}" != *" --print "* && "${_kooky_launch}" != *" -p "* ]]; then
        _kooky_argv+=("-r" "${_kooky_resume}")
    fi
    unset _kooky_launch
    # Record the id before maki is even running. The Lua module only reports
    # from a tool call, so a restored tab the user quits without one would
    # come back blank: kooky never learned which session this surface opened.
    # `conversation` is the same wire every other agent uses.
    if [[ -n "${_kooky_resume}" && -n "$KOOKY_SURFACE_ID" && -n "$KOOKY_HOOK_BIN" ]]; then
        "$KOOKY_HOOK_BIN" maki conversation "${_kooky_resume}" 2>/dev/null || true
        # `started`, not `running`. A shell tab the user typed `maki -r` into
        # is still `.terminal` until a lifecycle event promotes it
        # (`applyHookEvent` only swaps the agent off `isShell`). `conversation`
        # records the id and leaves the agent alone, so quitting kooky while
        # this maki is still up persists `agentId=terminal` and the next launch
        # is an empty shell. `started` promotes the icon without lighting the
        # spinner — a restored session is idle until its first turn.
        "$KOOKY_HOOK_BIN" maki started 2>/dev/null || true
    fi
    # The prompt is exported for exactly one launch: left behind in a shell's
    # environment (the tab's config still carries KOOKY_AGENT), the next bare
    # `maki` there would get it submitted again. `-p` is skipped — `maki -p
    # "…"` already answers, and a submit into a single-shot's buffer would be
    # written to a terminal that is gone.
    if [[ -n "${_kooky_prompt}" && "${_kooky_argv[*]}" != *" --print "* && "${_kooky_argv[*]}" != *" -p "* ]]; then
        export KOOKY_PROMPT="${_kooky_prompt}"
    fi
    unset _kooky_resume _kooky_prompt _kooky_options _kooky_sessions
    # Move to the directory a `--cwd` asked for. Compared with
    # `cd -P` on BOTH sides: `pwd -P` prints nothing on a removed directory,
    # and the old comparison then asked for `cd ""` — a cwd change that never
    # happens, reported as a hard failure that dropped the resume with it.
    if [[ -n "${_kooky_cwd}" && -d "${_kooky_cwd}" ]] \
        && [[ "$(pwd -P)" != "$(cd "${_kooky_cwd}" 2>/dev/null && pwd -P)" ]]; then
        cd "${_kooky_cwd}" || true
    fi
    _kooky_argv+=("$@")
    # maki's own errors (a refused session, a bad flag) must not vanish into a
    # tab that silently shows an empty conversation: copy stderr to this
    # surface's log as it streams, and name the exit status when it fails.
    _kooky_err="${TMPDIR:-/tmp}/kooky-maki-${KOOKY_SURFACE_ID:-nosurface}.err"
    if command -v tee >/dev/null 2>&1; then
        "$real" "${_kooky_argv[@]}" 2> >(tee "$_kooky_err" >&2)
        status=$?
    else
        "$real" "${_kooky_argv[@]}"
        status=$?
    fi
    if [[ ${status} -ne 0 ]]; then
        printf '\n  maki exited %s (stderr: %s)\n' "${status}" "${_kooky_err}" >&2
    fi
    \(agentMarkerCommand(slug: "maki", event: .ended))
    if [[ -n "$KOOKY_SURFACE_ID" && -n "$KOOKY_HOOK_BIN" ]]; then
        "$KOOKY_HOOK_BIN" maki ended 2>/dev/null
    fi
    exit ${status}
    """

}
