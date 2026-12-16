-- Makes the News downloader (Tools > News downloader) keep only what is
-- worth reading on an e-reader.
--
-- Before anything is downloaded, it skips:
--   1. items whose link matches SKIP_LINKS (radio or TV replays, videos);
--   2. items whose title matches SKIP_TITLES (weather, "VIDEO." items);
--   3. articles already downloaded from another feed during the same sync
--      (news sites list one article in several sections);
--   4. articles a previous sync rejected (see below).
--
-- Once an article is downloaded, it is rejected (not saved) when its page
-- matches one of SKIP_PAGES (video pages), its text contains one of
-- SKIP_TEXTS (video transcripts) or is shorter than MIN_WORDS words (news
-- briefs). Rejected links are remembered for a few
-- days, so the next sync doesn't download them again.
--
-- Skipped and rejected items don't count towards a feed's `limit`: with
-- limit = 3 you still get 3 articles that pass the filters, when the feed
-- has them.
--
-- Pages are lightened before KOReader reads them: scripts, styles, icons and
-- buttons are cut, and when the feed's `filter_element` names the article's
-- container ("div.c-body", "article", "div#text"), that container is cut out
-- of the page directly. KOReader's own HTML reader stops after 5000
-- elements, so on heavy pages it missed the article and kept the whole page.
-- The article then starts with its full title.
--
-- Titles are shortened for the file browser: a "REPORTAGE." style prefix is
-- dropped, a leading quote is dropped when a colon follows it, characters
-- a file name can't hold are replaced (typographic quotes, a dash for the
-- colon), and what is left is cut at MAX_TITLE characters. The article
-- itself keeps its full title. Accents lost by KOReader's feed reader are
-- restored in titles and feed folder names.
--
-- With SINGLE_FOLDER set, every feed's articles go to that one folder
-- instead of a folder per feed, so they read as a single list; each
-- article then names its source under its title ("franceinfo - Monde").
-- Set SINGLE_FOLDER to nil for a folder per feed.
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

local SKIP_TEXTS = {
    -- franceinfo: "Ce texte correspond à une partie de la retranscription du reportage"
    "une partie de la retranscription",
}

-- Pages rejected as a whole, matched against the page's HTML.
local SKIP_PAGES = {
    -- franceinfo video pages: a player and a caption
    'class="page%-content[^"]*content%-%-video',
}

-- Removed from the article once it is cut out of its page (simple
-- selectors, as for `filter_element`; the feed's `block_element` is added).
local DROP_ELEMENTS = {
    "div.media-embed", -- franceinfo: "À lire aussi" boxes
    "figure",          -- photos and their captions (images are not kept)
}

local MIN_WORDS = 350
local SINGLE_FOLDER = "Actualités"
local SOURCE_STYLE = "font-size: 0.85em; font-style: italic; text-indent: 0; text-align: left; margin-top: 0"
local H1_STYLE = "font-size: 1.3em; font-weight: bold; text-indent: 0; text-align: left"
local MAX_TITLE = 45 -- what one line of the file browser shows on a 6" screen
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

-- Cuts what KOReader doesn't need from a page: scripts, styles, inline icons,
-- buttons, forms, comments. Pages of news sites are mostly that.
local HEAVY_TAGS = { "script", "style", "svg", "noscript", "template", "iframe", "button", "form", "nav" }

local function stripHeavy(html)
    for _, tag in ipairs(HEAVY_TAGS) do
        html = html:gsub("<" .. tag .. "[%s>].-</" .. tag .. "%s*>", "")
    end
    return (html:gsub("<link%s[^>]*>", ""):gsub("<!%-%-.-%-%->", ""))
end

-- Whether an opening tag's attributes carry class `cls` / id `id`.
local function hasClass(attrs, cls)
    local list = attrs:match('class%s*=%s*"([^"]*)"') or attrs:match("class%s*=%s*'([^']*)'")
    if not list then return false end
    for token in list:gmatch("%S+") do
        if token == cls then return true end
    end
    return false
end

local function hasId(attrs, id)
    local v = attrs:match('id%s*=%s*"([^"]*)"') or attrs:match("id%s*=%s*'([^']*)'")
    return v == id
end

-- Finds the first element matching a simple selector ("tag", "tag.class",
-- "tag#id", ".class", "#id") from `init`, by counting opening and closing
-- tags of the same name. Returns where it starts, where its inner HTML
-- starts and ends, and where it ends; nil when there is none or it isn't
-- closed.
local function findElement(html, selector, init)
    local tag, kind, name = selector:match("^%s*([%w]*)([%.#]?)([%w_%-]*)%s*$")
    if not tag or (tag == "" and name == "") then return nil end
    local tag_pat = tag ~= "" and tag:lower() or "%a[%w]*"
    local pos = init or 1
    while true do
        local s, e, t, attrs = html:find("<(" .. tag_pat .. ")(%s[^>]*)>", pos)
        if kind == "" then
            local s2, e2, t2 = html:find("<(" .. tag_pat .. ")>", pos)
            if s2 and (not s or s2 < s) then s, e, t, attrs = s2, e2, t2, "" end
        end
        if not s then return nil end
        local ok = (kind == "") or (kind == "." and hasClass(attrs, name)) or (kind == "#" and hasId(attrs, name))
        if ok then
            local depth, i = 1, e + 1
            local open_pat, close_pat = "<" .. t .. "[%s>]", "</" .. t .. "%s*>"
            while depth > 0 do
                local os_ = html:find(open_pat, i)
                local cs, ce = html:find(close_pat, i)
                if not cs then return nil end
                if os_ and os_ < cs then
                    depth = depth + 1
                    i = os_ + 1
                else
                    depth = depth - 1
                    if depth == 0 then return s, e + 1, cs - 1, ce end
                    i = ce + 1
                end
            end
        end
        pos = e + 1
    end
end

-- The inner HTML of the first element matching `selector`, or nil.
local function extractElement(html, selector)
    local _, inner_s, inner_e = findElement(html, selector)
    if not inner_s then return nil end
    return html:sub(inner_s, inner_e)
end

-- `html` without the elements matching `selector`.
local function removeElements(html, selector)
    local pos = 1
    for _ = 1, 500 do
        local s, _, _, e = findElement(html, selector, pos)
        if not s then break end
        html = html:sub(1, s - 1) .. html:sub(e + 1)
        pos = s
    end
    return html
end

-- Drops DROP_ELEMENTS and the feed's block_element, and unwraps links:
-- the reader shows them as small raised text.
local function tidy(html, block_element)
    local drops = {}
    for _, sel in ipairs(DROP_ELEMENTS) do drops[#drops + 1] = sel end
    if type(block_element) == "table" then
        for _, sel in ipairs(block_element) do drops[#drops + 1] = sel end
    elseif type(block_element) == "string" then
        for sel in block_element:gmatch("[^,]+") do drops[#drops + 1] = sel end
    end
    for _, sel in ipairs(drops) do
        if type(sel) == "string" and sel:match("%S") then html = removeElements(html, sel) end
    end
    return (html:gsub("<a%s[^>]*>", ""):gsub("<a>", ""):gsub("</a%s*>", ""))
end

local function plainText(html)
    return (html:gsub("<[^>]+>", " "):gsub("&nbsp;", " "):gsub("&#160;", " "))
end

local function wordCount(text)
    local _, n = text:gsub("%S+", "")
    return n
end

local function utf8Len(s)
    local _, n = s:gsub("[^\128-\191]", "")
    return n
end

-- The first `n` characters of `s`.
local function utf8Head(s, n)
    local count, i = 0, 1
    while i <= #s do
        local c = s:byte(i)
        if c < 0x80 or c >= 0xC0 then
            count = count + 1
            if count > n then return s:sub(1, i - 1) end
        end
        i = i + 1
    end
    return s
end

local QUOTES = { '"', "\226\128\156", "\194\171" } -- " “ «
local COLONS = { " : ", "\194\160: ", "\194\160:\194\160", " :\194\160" }

-- A title for the file browser: no "REPORTAGE." prefix, no leading quote
-- when a colon follows it, at most MAX_TITLE characters.
local function shortTitle(title, max)
    local t = util.trim(title)
    -- "REPORTAGE. ", "INFOGRAPHIES. ", "VRAI OU FAUX. ": no lowercase, 4 capitals
    -- or more (so "ONU. ", "USA. " stay).
    local prefix = t:match("^([^%l%.]+)%.%s+")
    if prefix and #prefix <= 30 and select(2, prefix:gsub("%u", "")) >= 4 then
        t = t:sub(#prefix + 1):gsub("^%.%s+", "")
    end
    for _, q in ipairs(QUOTES) do
        if t:sub(1, #q) == q then
            for _, colon in ipairs(COLONS) do
                local s, e = t:find(colon, 1, true)
                if s then
                    t = t:sub(e + 1)
                    break
                end
            end
            break
        end
    end
    t = util.trim(t)
    -- File names can't hold " : ? / * < > | \ (KOReader turns them into "_"):
    -- typographic quotes, a dash for the colon, nothing for the rest.
    local open_quote = true
    t = t:gsub('"', function()
        open_quote = not open_quote
        return open_quote and "\226\128\157" or "\226\128\156" -- ” “
    end)
    t = t:gsub("\194\160", " ") -- no-break spaces, around French punctuation
    t = t:gsub("%s*:%s*", " \226\128\147 ") -- " – "
    t = t:gsub("%s*%?", ""):gsub("/", "-"):gsub("[%*<>|\\]", "")
    t = util.trim(t:gsub("%s+", " "))
    t = t:sub(1, 1):upper() .. t:sub(2)
    max = max or MAX_TITLE
    if max and utf8Len(t) > max then
        local head = utf8Head(t, max)
        local cut = head:match("^(.*%S)%s+%S*$") or head
        t = cut:gsub("[%s,;:%.%-]+$", "") .. "…"
    end
    return t
end

-- Links rejected by a previous sync: link -> time, in the news folder.
local function rejectedPath(dir)
    if not dir then return nil end
    if dir:sub(-1) ~= "/" then dir = dir .. "/" end
    return dir .. ".news-filter-rejected.lua"
end

local function loadRejected(dir, keep_days, now)
    local path = rejectedPath(dir)
    local ok, t = pcall(dofile, path)
    local out = {}
    if ok and type(t) == "table" then
        local cutoff = (now or os.time()) - (keep_days or 5) * 86400
        for link, ts in pairs(t) do
            if type(link) == "string" and type(ts) == "number" and ts >= cutoff then out[link] = ts end
        end
    end
    return out
end

local function saveRejected(dir, rejected)
    local path = rejectedPath(dir)
    if not path then return end
    local lines = { "return {" }
    for link, ts in pairs(rejected) do
        lines[#lines + 1] = string.format("    [%q] = %d,", link, ts)
    end
    lines[#lines + 1] = "}"
    local f = io.open(path, "w")
    if not f then return end
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
end

userpatch.registerPatchPluginFunc("newsdownloader", function(plugin)
    -- Links and titles already downloaded during the current sync.
    local seen_links, seen_titles = {}, {}
    -- Links rejected by this or a previous sync (link -> time).
    local rejected = {}
    -- link -> {short = title for the file browser, full = full title}
    local titles = {}
    -- The feed being processed: its limit, how many articles it kept, and
    -- what happened to the last article handed to createEpub.
    local current = nil

    local function itemKeys(item)
        local ok_link, link = pcall(plugin.getFeedLink, item.link)
        local title = item._nf_full_title
        if not title then
            local ok_title, t = pcall(plugin.getFeedTitle, item.title)
            title = ok_title and type(t) == "string" and util.trim(toUtf8(t)) or nil
        end
        link = ok_link and normalizeLink(link) or nil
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
        if not why and link and rejected[link] then
            why = "rejected before"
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
        seen_links, seen_titles, titles = {}, {}, {}
        local ok, n = pcall(purgeOld, self.download_dir, KEEP_DAYS)
        if not ok then
            logger.warn("news-downloader-filter: purge failed:", n)
        elseif n > 0 then
            logger.info("news-downloader-filter: deleted", n, "articles older than", KEEP_DAYS, "days")
        end
        local okr, r = pcall(loadRejected, self.download_dir, KEEP_DAYS)
        rejected = okr and r or {}
        local ret = { pcall(orig_load, self, ...) }
        pcall(saveRejected, self.download_dir, rejected)
        if not ret[1] then error(ret[2], 0) end
        return unpack(ret, 2)
    end

    local orig_processFeed = plugin.processFeed
    plugin.processFeed = function(self, feed_type, feeds, cookies, http_auth, limit, ...)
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
                    local link, full = itemKeys(item)
                    if full then
                        item._nf_full_title = full
                        local short = shortTitle(full)
                        item.title = short
                        if link then titles[link] = { short = short, full = full } end
                    end
                    table.insert(kept, item)
                end
            end
            parent[key] = kept
            -- The feed's title names its folder: fix its encoding too.
            local source
            local ok_t, feed_title = pcall(plugin.getFeedTitle, parent.title)
            if ok_t and type(feed_title) == "string" then
                -- "franceinfo- Éco / Conso" -> "franceinfo - Éco - Conso" ("/" can't be in a folder name)
                source = util.trim(toUtf8(feed_title):gsub("%s*/%s*", " - "):gsub("(%S)%- ", "%1 - "))
                parent.title = source
            end
            if SINGLE_FOLDER then
                -- Every feed in one folder; the article names its source instead.
                parent.title = SINGLE_FOLDER
                if source and source ~= "" then
                    for _, item in ipairs(kept) do
                        local link = itemKeys(item)
                        if link and titles[link] then titles[link].source = source end
                    end
                end
            end
        end)
        if not ok then
            -- Never break the sync: fall back to the unfiltered feed.
            logger.warn("news-downloader-filter: filter failed, feed left as is:", err)
        end
        -- The limit is applied here, counting only the articles kept.
        current = { limit = tonumber(limit) or 0, kept = 0 }
        local ret = { pcall(orig_processFeed, self, feed_type, feeds, cookies, http_auth, 0, ...) }
        current = nil
        if not ret[1] then error(ret[2], 0) end
        return unpack(ret, 2)
    end

    local function full()
        return current and current.limit > 0 and current.kept >= current.limit
    end

    -- Counts the article unless createEpub rejected it, and remembers it
    -- so later feeds skip it.
    local function after(feed)
        if current then
            if current.last ~= "rejected" then current.kept = current.kept + 1 end
            current.last = nil
        end
        pcall(remember, feed)
    end

    local orig_downloadFeed = plugin.downloadFeed
    plugin.downloadFeed = function(self, feed, ...)
        if full() then return end
        if current then current.last = nil end
        local ret = orig_downloadFeed(self, feed, ...)
        after(feed)
        return ret
    end

    local orig_createFromDescription = plugin.createFromDescription
    plugin.createFromDescription = function(self, feed, title, ...)
        if full() then return end
        if current then current.last = nil end
        -- The article's heading: its full title, not the file browser's short one.
        if type(feed) == "table" and feed._nf_full_title then title = feed._nf_full_title end
        local ret = orig_createFromDescription(self, feed, title, ...)
        after(feed)
        return ret
    end

    -- "<p>franceinfo - Monde</p>" under the title, in single-folder mode.
    local function sourceLine(t)
        if not (SINGLE_FOLDER and t and t.source) then return "" end
        local src = t.source:gsub("&", "&amp;"):gsub("<", "&lt;")
        return string.format('<p style="%s">%s</p>', SOURCE_STYLE, src)
    end

    -- Lightens the page, cuts the article out of it, and rejects transcripts
    -- and briefs before the EPUB is written.
    local ok_backend, backend = pcall(require, "epubdownloadbackend")
    if not ok_backend or type(backend) ~= "table" or not backend.createEpub then
        logger.warn("news-downloader-filter: no epubdownloadbackend, article checks off")
        return
    end
    local orig_createEpub = backend.createEpub
    backend.createEpub = function(this, epub_path, html, url, include_images, message,
                                  filter_enable, filter_element, block_element, ...)
        local link = normalizeLink(url)
        local cut = false
        local ok, new_html, reason = pcall(function()
            if matchesAny(html, SKIP_PAGES) then return nil, "video page" end
            local light = stripHeavy(html)
            -- Articles built from the feed's own text: drop KOReader's note
            -- about downloading the full article.
            if not filter_enable then
                light = light:gsub("<footer><small>.-</small></footer>", "")
            end
            local body
            -- KOReader hands the selectors over as a list; a string is split here.
            local selectors = {}
            if type(filter_element) == "table" then
                selectors = filter_element
            elseif type(filter_element) == "string" then
                for selector in filter_element:gmatch("[^,]+") do selectors[#selectors + 1] = selector end
            end
            if filter_enable then
                for _, selector in ipairs(selectors) do
                    body = type(selector) == "string" and extractElement(light, selector) or nil
                    if body and wordCount(plainText(body)) > 0 then break end
                    body = nil
                end
            end
            local text = plainText(body or light:match("<body[^>]*>(.*)</body>") or light)
            if matchesAny(text, SKIP_TEXTS) then return nil, "transcript" end
            local words = wordCount(text)
            if MIN_WORDS and words < MIN_WORDS then return nil, words .. " words" end
            local t = link and titles[link]
            if body then
                cut = true
                body = tidy(body, block_element)
                local head_title = t and t.short or (light:match("<title[^>]*>(.-)</title>") or "")
                local h1 = t and t.full or head_title
                return string.format('<!DOCTYPE html><html><head><meta charset="UTF-8"><title>%s</title></head>'
                    .. '<body><h1 style="%s">%s</h1>%s%s</body></html>', head_title, H1_STYLE, h1,
                    sourceLine(t), body)
            end
            -- Built from the feed's own text: tidy it the same way.
            if not filter_enable then
                light = tidy(light, block_element)
                light = light:gsub("<h1>", function() return '<h1 style="' .. H1_STYLE .. '">' end, 1)
                local src = sourceLine(t)
                if src ~= "" then light = light:gsub("</h1>", function() return "</h1>" .. src end, 1) end
            end
            if t then
                light = light:gsub("<title[^>]*>.-</title>",
                    function() return "<title>" .. t.short .. "</title>" end, 1)
            end
            return light
        end)
        if ok and not new_html then
            logger.info("news-downloader-filter: rejecting", url, "(" .. tostring(reason) .. ")")
            if link then rejected[link] = os.time() end
            if current then current.last = "rejected" end
            return
        end
        if not ok then
            logger.warn("news-downloader-filter: article check failed, page left as is:", new_html)
            new_html, cut = html, false
        end
        -- An article already cut out needs no more filtering by KOReader.
        return orig_createEpub(this, epub_path, new_html, url, include_images, message,
                               filter_enable and not cut, filter_element, block_element, ...)
    end
end)
