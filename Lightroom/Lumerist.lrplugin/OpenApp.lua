-- Starts the Lumerist app on macOS and Windows: in the background when
-- Lightroom starts (Init.lua), and with its window in front from
-- File > Plug-in Extras > Open Lumerist (OpenAppMenu.lua).
local LrTasks = import "LrTasks"
local LrDialogs = import "LrDialogs"

local OpenApp = {}

-- Named in the dialogs shown when the app cannot be found, and opened by
-- their "Download Lumerist" button.
OpenApp.downloadPage = "https://github.com/ziago/Lumerist/releases/latest"

-- The app is missing ------------------------------------------------------------
-- The plug-in does nothing on its own. Someone who installed only the plug-in
-- (by hand, or from a listing that names the app in small print) would see
-- nothing at all, so Lightroom's start says so, until the app is found or the
-- note is turned off. An app that was installed once and then removed leaves
-- its settings behind: then Lightroom starts quietly, as it always did.

-- Lightroom is still opening its catalog right after the plug-in starts.
OpenApp.noticeDelaySeconds = 5
-- Plug-in preference set by "Don't Show Again".
OpenApp.noticeOffKey = "appMissingNoticeOff"

local function computerName()
    return WIN_ENV and "PC" or "Mac"
end

--- What to do to get the app, with the download page in full (it is also
--- the fallback when the browser does not open).
function OpenApp.installSteps()
    local place = WIN_ENV and "install it" or "move it to Applications"
    return "Download it from " .. OpenApp.downloadPage .. ", " .. place .. " and open it once."
end

local function openDownloadPage()
    import("LrHttp").openUrlInBrowser(OpenApp.downloadPage)
end

local function pluginPrefs()
    local ok, prefs = pcall(function() return import("LrPrefs").prefsForPlugin() end)
    if ok then return prefs end
    return nil
end

--- Shown when Open Lumerist (the menu) cannot find the app.
function OpenApp.explainMissingApp()
    local choice = LrDialogs.confirm(
        "The Lumerist app was not found on this " .. computerName() .. ".",
        "The plug-in works only together with the free Lumerist app. " .. OpenApp.installSteps(),
        "Download Lumerist",
        "Cancel"
    )
    if choice == "ok" then openDownloadPage() end
end

--- Shown once per Lightroom start while the app was never installed. Must
--- run inside a task (it waits for Lightroom to finish opening).
function OpenApp.noticeMissingApp()
    local prefs = pluginPrefs()
    if prefs and prefs[OpenApp.noticeOffKey] then return end
    LrTasks.sleep(OpenApp.noticeDelaySeconds)
    local choice = LrDialogs.confirm(
        "Lumerist needs its app",
        "The Lumerist plug-in is installed, but the free Lumerist app was not found on this " .. computerName() ..
            ". The plug-in works only together with it. " .. OpenApp.installSteps() ..
            " Lumerist then connects to Lightroom by itself.",
        "Download Lumerist",
        "Not Now",
        -- Offered only when it can be remembered.
        prefs and "Don't Show Again" or nil
    )
    if choice == "ok" then
        openDownloadPage()
    elseif choice == "other" and prefs then
        prefs[OpenApp.noticeOffKey] = true
    end
end

-- Windows ---------------------------------------------------------------------
-- The Windows app writes %APPDATA%\Lumerist\plugin-link.json every time it
-- starts: { "exe": "C:\\...\\Lumerist.exe", "openWithLightroom": true }.
-- The plug-in reads it instead of querying the registry or the process list.
-- The app runs as a single instance: a second launch hands its arguments to
-- the running copy and exits, so nothing needs checking here first.

OpenApp.linkFolderName = "Lumerist"
OpenApp.linkFileName = "plugin-link.json"

--- Folders that may hold plugin-link.json, most likely first. The app writes
--- it under %APPDATA% (…\AppData\Roaming). Lightroom's own "appData" folder
--- may be a folder inside it (…\Roaming\Adobe\Lightroom), so the plug-in
--- climbs out of that one; the home folder's AppData\Roaming is tried too.
--- Every candidate belongs to the user, as the file names a program to start.
function OpenApp.windowsLinkFolders()
    local LrPathUtils = import "LrPathUtils"
    local folders = {}
    local function add(folder)
        if type(folder) == "string" and folder ~= "" then
            folders[#folders + 1] = LrPathUtils.child(folder, OpenApp.linkFolderName)
        end
    end
    local hasEnvironment, roaming = pcall(function() return os.getenv("APPDATA") end)
    if hasEnvironment then add(roaming) end
    local appData = LrPathUtils.getStandardFilePath("appData")
    add(appData)
    if type(appData) == "string" and appData:lower():match("\\adobe\\lightroom\\?$") then
        add(LrPathUtils.parent(LrPathUtils.parent(appData)))
    end
    local home = LrPathUtils.getStandardFilePath("home")
    if type(home) == "string" and home ~= "" then
        add(LrPathUtils.child(LrPathUtils.child(home, "AppData"), "Roaming"))
    end
    return folders
end

--- The app's path and options from plugin-link.json, or nil and a reason.
function OpenApp.readWindowsLink()
    local LrPathUtils = import "LrPathUtils"
    local LrFileUtils = import "LrFileUtils"
    local path
    for _, folder in ipairs(OpenApp.windowsLinkFolders()) do
        local candidate = LrPathUtils.child(folder, OpenApp.linkFileName)
        if LrFileUtils.exists(candidate) then
            path = candidate
            break
        end
    end
    if not path then return nil, "missing" end
    local ok, link = pcall(require("Json").decode, LrFileUtils.readFile(path))
    if not ok or type(link) ~= "table" or type(link.exe) ~= "string" then return nil, "unreadable" end
    local exe = link.exe
    if not OpenApp.isPlainWindowsExe(exe) then return nil, "invalid" end
    -- Uninstalling the app leaves this file behind: `start` on a missing exe
    -- would show a Windows error each time Lightroom starts.
    if LrFileUtils.exists(exe) ~= "file" then return nil, "gone" end
    return { exe = exe, openWithLightroom = link.openWithLightroom ~= false }
end

--- A plain absolute path to Lumerist.exe, with nothing cmd.exe would read as
--- quoting, variables or escapes.
function OpenApp.isPlainWindowsExe(exe)
    return type(exe) == "string" and exe:match("^%a:\\") ~= nil and not exe:find('[%c"%%^]')
        and exe:lower():match("\\lumerist%.exe$") ~= nil
end

--- Lumerist.exe in the installer's folder (%LOCALAPPDATA%\Programs\Lumerist,
--- which cannot be changed). It finds an app that was installed but never
--- opened, so has not written plugin-link.json yet. Returns the path, or nil
--- and "missing" (not there) or "odd" (there, but on a path cmd.exe would
--- misread: it cannot be started, yet the app is installed).
function OpenApp.defaultWindowsExe()
    local LrPathUtils = import "LrPathUtils"
    local hasEnvironment, localAppData = pcall(function() return os.getenv("LOCALAPPDATA") end)
    if not hasEnvironment or type(localAppData) ~= "string" or localAppData == "" then
        local home = LrPathUtils.getStandardFilePath("home")
        if type(home) ~= "string" or home == "" then return nil, "missing" end
        localAppData = LrPathUtils.child(LrPathUtils.child(home, "AppData"), "Local")
    end
    local exe = LrPathUtils.child(LrPathUtils.child(LrPathUtils.child(localAppData, "Programs"), "Lumerist"), "Lumerist.exe")
    if import("LrFileUtils").exists(exe) ~= "file" then return nil, "missing" end
    if not OpenApp.isPlainWindowsExe(exe) then return nil, "odd" end
    return exe
end

--- `start` returns at once (LrTasks.execute waits for the command), and
--- Lightroom runs the line through cmd.exe, which drops one pair of outer
--- quotes: hence the extra pair.
function OpenApp.windowsCommand(exe, argument)
    return '"start "" "' .. exe .. '" ' .. argument .. '"'
end

function OpenApp.launchWithLightroomOnWindows()
    LrTasks.startAsyncTask(function()
        local link, reason = OpenApp.readWindowsLink()
        if link then
            if link.openWithLightroom then
                LrTasks.execute(OpenApp.windowsCommand(link.exe, "--with-lightroom"))
            end
            return
        end
        -- No usable link file: the installer's folder may still hold the app
        -- (never opened, or the link names an old portable copy).
        local exe, absent = OpenApp.defaultWindowsExe()
        if exe then
            LrTasks.execute(OpenApp.windowsCommand(exe, "--with-lightroom"))
            return
        end
        -- A link file at all (even to a removed program) means the app was
        -- here once; an exe on an odd path means it still is. Both: quiet.
        if reason ~= "missing" or absent ~= "missing" then return end
        OpenApp.noticeMissingApp()
    end)
end

function OpenApp.runOnWindows()
    local link = OpenApp.readWindowsLink()
    local exe = link and link.exe or OpenApp.defaultWindowsExe()
    if exe and LrTasks.execute(OpenApp.windowsCommand(exe, "--show-window")) == 0 then
        return true
    end
    OpenApp.explainMissingApp()
    return false
end

-- macOS -----------------------------------------------------------------------

OpenApp.bundleIdentifier = "io.github.ziago.lumerist"

-- `open` starts Lumerist, or brings it forward like a Dock click when it is
-- already running. --show-window keeps the window visible on a fresh launch
-- even with "Start with the window hidden" on.
OpenApp.commands = {
    "open -b " .. OpenApp.bundleIdentifier .. " --args --show-window",
    "open -a Lumerist --args --show-window",
}

-- Run as Lightroom starts: opens Lumerist in the background (no window, no
-- focus) unless it already runs or "Open Lumerist when Lightroom starts" is
-- off in its General settings. `defaults read` prints 0 when it is off.
OpenApp.launchCommand =
    "[ \"$(defaults read " .. OpenApp.bundleIdentifier .. " org.lumerist.open-with-lightroom 2>/dev/null)\" = 0 ]" ..
    " || pgrep -xq LumeristApp" ..
    " || open -g -b " .. OpenApp.bundleIdentifier .. " --args --with-lightroom"

-- Succeeds when the app's settings exist: it ran on this Mac at least once.
-- They stay behind when the app is deleted.
OpenApp.everOpenedCommand = "defaults read " .. OpenApp.bundleIdentifier .. " >/dev/null 2>&1"

function OpenApp.launchWithLightroom()
    if WIN_ENV then return OpenApp.launchWithLightroomOnWindows() end
    LrTasks.startAsyncTask(function()
        if LrTasks.execute(OpenApp.launchCommand) == 0 then return end
        -- Not opened. An app that ran here before was removed on purpose (or
        -- sits on a disk that is not connected): Lightroom starts quietly.
        if LrTasks.execute(OpenApp.everOpenedCommand) == 0 then return end
        OpenApp.noticeMissingApp()
    end)
end

-- Must run inside a task (LrTasks.execute). Returns true when the app opened.
function OpenApp.run()
    if WIN_ENV then return OpenApp.runOnWindows() end
    for _, command in ipairs(OpenApp.commands) do
        if LrTasks.execute(command) == 0 then
            return true
        end
    end
    OpenApp.explainMissingApp()
    return false
end

return OpenApp
