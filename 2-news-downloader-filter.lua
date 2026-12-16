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

local logger = require("logger")
local userpatch = require("userpatch")
local util = require("util")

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
