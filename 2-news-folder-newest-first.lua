-- Lists the News downloader's articles newest first, in its feed folders
-- only: the rest of the file browser keeps your own sort order.
--
-- The News downloader names each article "26-12-16_07-46_Title.epub" (its
-- publication date), so sorting by name gives the oldest first and sorting
-- by date gives the download order (a sync fetches the newest article
-- first, so it gets the oldest file date). This patch sorts the files of
-- each feed folder by name, reversed, whatever the file browser's sort
-- settings are.
--
-- In those folders, an article is listed by its title alone: the
-- "26-12-16_07-46_" prefix and the ".epub" suffix are hidden, and its
-- publication date ("16/12 07:46") is shown on the right instead of its
-- size. Only what is shown changes; files keep their names.
--
-- The News downloader's folder is read from its settings (Tools > News
-- downloader > Settings > Change download folder), <data dir>/news/ by
-- default.

local DataStorage = require("datastorage")
local FileChooser = require("ui/widget/filechooser")
local LuaSettings = require("luasettings")
local ffiUtil = require("ffi/util")
local logger = require("logger")

local function realDir(path)
    local real = path and ffiUtil.realpath(path)
    return real and real:gsub("/+$", "") or nil
end

local function newsFolder()
    local ok, s = pcall(LuaSettings.open, LuaSettings, DataStorage:getSettingsDir() .. "/news_settings.lua")
    local custom = ok and s and s:readSetting("custom_dl_dir")
    if type(custom) ~= "string" or custom == "" then
        custom = DataStorage:getFullDataDir() .. "/news"
    end
    return realDir(custom)
end

-- "26-12-16_07-46_Title.epub" -> "Title", publication time; nil without the prefix.
local function splitName(name)
    local y, mo, d, h, mi, rest = name:match("^(%d%d)%-(%d%d)%-(%d%d)_(%d%d)%-(%d%d)_(.+)$")
    if not y then return nil end
    local title = rest:gsub("%.[%w]+$", "")
    if title == "" then return nil end
    local t = os.time{ year = 2000 + tonumber(y), month = tonumber(mo), day = tonumber(d),
                       hour = tonumber(h), min = tonumber(mi), sec = 0 }
    return title, t
end

-- Is `path` one of the feed folders, a direct sub-folder of the news folder?
local function isFeedFolder(path)
    local real = realDir(path)
    if not real then return false end
    local parent = real:match("^(.*)/[^/]+$")
    return parent ~= nil and parent == newsFolder()
end

local orig_genItemTable = FileChooser.genItemTable

function FileChooser:genItemTable(dirs, files, path)
    local ok, feed_folder = pcall(isFeedFolder, path)
    if not (ok and feed_folder) then
        return orig_genItemTable(self, dirs, files, path)
    end
    -- For this call only: sort by name, reversed.
    local had_collate = rawget(self, "getCollate")
    local had_sorting = rawget(self, "getSortingFunction")
    self.getCollate = function(this)
        return this.collates.strcoll, "strcoll"
    end
    self.getSortingFunction = function(this, collate, _reverse)
        return FileChooser.getSortingFunction(this, collate, true)
    end
    local done, item_table = pcall(orig_genItemTable, self, dirs, files, path)
    self.getCollate = had_collate
    self.getSortingFunction = had_sorting
    if not done then
        logger.warn("news-folder-newest-first: falling back to the usual order:", item_table)
        return orig_genItemTable(self, dirs, files, path)
    end
    for _, item in ipairs(item_table) do
        if item.is_file and type(item.text) == "string" then
            local title, t = splitName(item.text)
            if title then
                item.text = title
                item.mandatory = os.date("%d/%m %H:%M", t)
            end
        end
    end
    return item_table
end
