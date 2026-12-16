-- Makes the News downloader (Tools > News downloader) skip what isn't worth
-- reading on an e-reader, before anything is downloaded:
--   1. items whose link matches SKIP_LINKS (radio or TV replays, videos);
--   2. items whose title matches SKIP_TITLES (weather, "VIDEO." items);
--   3. articles already downloaded from another feed during the same sync
--      (news sites list one article in several sections).
--
-- Skipped items don't count towards a feed's `limit`: with limit = 3 you
-- still get the first 3 articles that pass the filters.
--
-- It also deletes, at the start of each sync, the articles older than
-- KEEP_DAYS (by the date at the start of their file name, which is the
-- article's publication date; by the file's date when there is none), with
-- their reading data (.sdr) and history entry, the way the file browser
-- deletes a book. Only article files in the feed folders of the News
-- downloader's folder are touched; feed_config.lua never is. A feed folder
-- left empty is removed. Set KEEP_DAYS to nil to keep everything.
--
-- Patterns are Lua patterns (https://www.lua.org/manual/5.1/manual.html#5.4.1):
-- escape "-" as "%-" and "." as "%.". Titles are matched as written, case
-- included, after HTML entities are decoded.

local SKIP_LINKS = {
    "/replay%-radio/",
    "/replay%-magazine/",
    "/replay%-video/",
    "/video/",
}

local SKIP_TITLES = {
    "^VIDEO",
    "^VIDÉO",
    "^Vidéo",
    "[Mm]étéo",
}

local KEEP_DAYS = 5

local logger = require("logger")
local userpatch = require("userpatch")
local util = require("util")

local ARTICLE_EXT = { epub = true, html = true, htm = true, pdf = true }

-- Publication time from a News downloader file name, "26-12-16_07-46_Title.epub".
local function nameTime(name)
    local y, mo, d, h, mi = name:match("^(%d%d)%-(%d%d)%-(%d%d)_(%d%d)%-(%d%d)_")
    if not y then return nil end
    return os.time{ year = 2000 + tonumber(y), month = tonumber(mo), day = tonumber(d),
                    hour = tonumber(h), min = tonumber(mi), sec = 0 }
end

local function deleteArticle(path)
    if not os.remove(path) then return false end
    -- Same clean-up as FileManager:deleteFile(); each step is optional.
    pcall(function() require("docsettings").updateLocation(path) end)
    pcall(function() require("readhistory"):fileDeleted(path) end)
    pcall(function() require("readcollection"):removeItem(path) end)
    pcall(function() require("ui/widget/booklist").resetBookInfoCache(path) end)
    return true
end

-- Deletes articles older than keep_days in the feed folders of `dir`.
-- Returns how many were deleted.
local function purgeOld(dir, keep_days, now)
    local lfs = require("libs/libkoreader-lfs")
    if not dir or not keep_days or lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    if dir:sub(-1) ~= "/" then dir = dir .. "/" end
    local cutoff = (now or os.time()) - keep_days * 86400
    local deleted = 0
    for feed in lfs.dir(dir) do
        local feed_dir = dir .. feed
        if feed:sub(1, 1) ~= "." and lfs.attributes(feed_dir, "mode") == "directory" then
            local old = {}
            for name in lfs.dir(feed_dir) do
                local ext = name:match("%.([^.]+)$")
                local path = feed_dir .. "/" .. name
                if name:sub(1, 1) ~= "." and ext and ARTICLE_EXT[ext:lower()]
                        and lfs.attributes(path, "mode") == "file" then
                    local t = nameTime(name) or lfs.attributes(path, "modification")
                    if t and t < cutoff then old[#old + 1] = path end
                end
            end
            for _, path in ipairs(old) do
                if deleteArticle(path) then deleted = deleted + 1 end
            end
            lfs.rmdir(feed_dir) -- only succeeds when the folder is empty
        end
    end
    return deleted
end

-- Some feeds (franceinfo) come out of KOReader's feed parser with accented
-- letters as single Latin-1 bytes mixed with UTF-8: "M\233t\233o" instead of
-- "Météo". Re-encode such stray bytes as UTF-8 so title patterns match.
local function toUtf8(s)
    local out, i, n = {}, 1, #s
    while i <= n do
        local c = s:byte(i)
        local len = c < 0x80 and 1 or (c >= 0xC2 and c <= 0xDF) and 2
            or (c >= 0xE0 and c <= 0xEF) and 3 or (c >= 0xF0 and c <= 0xF4) and 4 or 0
        local valid = len > 0 and i + len - 1 <= n
        for k = i + 1, i + len - 1 do
            local b = s:byte(k)
            if not b or b < 0x80 or b > 0xBF then valid = false break end
        end
        if valid then
            table.insert(out, s:sub(i, i + len - 1))
            i = i + len
        else
            table.insert(out, string.char(0xC0 + math.floor(c / 64), 0x80 + c % 64))
            i = i + 1
        end
    end
    return table.concat(out)
end

local function normalizeLink(link)
    if type(link) ~= "string" then return nil end
    return (link:gsub("#.*$", ""):gsub("%?.*$", ""))
end

local function matchesAny(text, patterns)
    if not text then return nil end
    for _, pattern in ipairs(patterns) do
        if text:find(pattern) then
            return pattern
        end
    end
end

userpatch.registerPatchPluginFunc("newsdownloader", function(plugin)
    -- Links and titles already downloaded during the current sync.
    local seen_links, seen_titles = {}, {}

    local function itemKeys(item)
        local ok_link, link = pcall(plugin.getFeedLink, item.link)
        local ok_title, title = pcall(plugin.getFeedTitle, item.title)
        link = ok_link and normalizeLink(link) or nil
        title = ok_title and type(title) == "string" and util.trim(toUtf8(title)) or nil
        return link, title
    end

    local function remember(item)
        local link, title = itemKeys(item)
        if link then seen_links[link] = true end
        if title then seen_titles[title] = true end
    end

    local function keep(item)
        local link, title = itemKeys(item)
        local why = matchesAny(link, SKIP_LINKS) or matchesAny(title, SKIP_TITLES)
        if not why and ((link and seen_links[link]) or (title and seen_titles[title])) then
            why = "already downloaded"
        end
        if why then
            logger.info("news-downloader-filter: skipping", title or link, "(" .. why .. ")")
            return false
        end
        return true
    end

    -- Returns the parent table and key holding the item list, or nil.
    local function itemList(feeds)
        if type(feeds) ~= "table" then return nil end
        if type(feeds.rss) == "table" and type(feeds.rss.channel) == "table" then
            return feeds.rss.channel, "item"
        elseif type(feeds.feed) == "table" then
            return feeds.feed, "entry"
        end
    end

    local orig_load = plugin.loadConfigAndProcessFeeds
    plugin.loadConfigAndProcessFeeds = function(self, ...)
        seen_links, seen_titles = {}, {}
        local ok, n = pcall(purgeOld, self.download_dir, KEEP_DAYS)
        if not ok then
            logger.warn("news-downloader-filter: purge failed:", n)
        elseif n > 0 then
            logger.info("news-downloader-filter: deleted", n, "articles older than", KEEP_DAYS, "days")
        end
        return orig_load(self, ...)
    end

    local orig_processFeed = plugin.processFeed
    plugin.processFeed = function(self, feed_type, feeds, ...)
        local ok, err = pcall(function()
            local parent, key = itemList(feeds)
            local items = parent and parent[key]
            if type(items) ~= "table" then return end
            if items[1] == nil and items.title then
                items = { items } -- single-item feed
            end
            local kept = {}
            for _, item in ipairs(items) do
                if keep(item) then
                    table.insert(kept, item)
                end
            end
            parent[key] = kept
        end)
        if not ok then
            -- Never break the sync: fall back to the unfiltered feed.
            logger.warn("news-downloader-filter: filter failed, feed left as is:", err)
        end
        return orig_processFeed(self, feed_type, feeds, ...)
    end

    -- Remember what was actually downloaded, so later feeds skip it.
    local orig_downloadFeed = plugin.downloadFeed
    plugin.downloadFeed = function(self, feed, ...)
        local ret = orig_downloadFeed(self, feed, ...)
        pcall(remember, feed)
        return ret
    end

    local orig_createFromDescription = plugin.createFromDescription
    plugin.createFromDescription = function(self, feed, ...)
        local ret = orig_createFromDescription(self, feed, ...)
        pcall(remember, feed)
        return ret
    end
end)
