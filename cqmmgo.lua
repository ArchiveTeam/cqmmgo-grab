local urlparse = require("socket.url")
local https = require("ssl.https")
local cjson = require("cjson")
local cjson_safe = require("cjson.safe")
local utf8 = require("utf8")
local html_entities = require("htmlEntities")

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local concurrency = tonumber(os.getenv("concurrency")) or 1
local item_type = nil
local item_name = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0
local content_type = ""

local discovered_outlinks = {}
local discovered_items = {}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {}
local marker_cookie = nil

local desktop_pattern = "^https://go%.cqmmgo%.com/([a-z]+%-[0-9]+%-thread%-[0-9]+)%-[0-9%-]+%.html$"
local discussion_query = "%?bid=([0-9]+)&fid=%1&tid=([0-9]+)&page=[1-9][0-9]*&perPage=10&uid=0&nextDate=0&authorUid=0&sortBy=0&showType=0&SOURCE=browser$"
local discussion_path = "%-([1-9][0-9]*)%-thread%-([1-9][0-9]*)%-[0-9]+"
local post_pattern = "redirect/post%?fid=([1-9][0-9]*)&tid=([1-9][0-9]*)&pid=([1-9][0-9]*)"

local discussion_paths = {
  ["thread"]="forum-%s-thread-%s-%d-1.html",
  ["board"]="board-%s-thread-%s-%d.html"
}

local item_patterns = {
  ["^https?://go%.cqmmgo%.com/api/app/getThreadView" .. discussion_query] = "thread",
  ["^https?://go%.cqmmgo%.com/api/app/getBoardPageInfo" .. discussion_query] = "board",
  ["^https?://go%.cqmmgo%.com/forum" .. discussion_path .. "%-[0-9]+%.html"] = "thread",
  ["^https?://chongqing%.19lou%.com/forum" .. discussion_path .. "%-[0-9]+%.html"] = "thread",
  ["^https?://go%.cqmmgo%.com/wap/forum" .. discussion_path .. "%-[0-9%-]+%.html"] = "thread",
  ["^https?://go%.cqmmgo%.com/board" .. discussion_path .. "%.html"] = "board",
  ["^https?://go%.cqmmgo%.com/wap/board" .. discussion_path .. "%.html"] = "board",
  ["^https?://go%.cqmmgo%.com/" .. post_pattern] = "thread",
  ["^https?://go%.cqmmgo%.com/board/" .. post_pattern] = "thread",
  ["^https?://(go%.cqmmgo%.com/api/board/getBoardThreadList%?bid=[1-9][0-9]*&page=[1-9][0-9]*&perPage=10&SOURCE=browser)$"] = "listing",
  ["^https?://(go%.cqmmgo%.com/api/thread/getThreadPage%?fid=[1-9][0-9]*&page=[1-9][0-9]*&perPage=30&orderBy=createdAt&listType=all&withoutStick=true&onlyStick=false&SOURCE=browser)$"] = "listing",
  ["^https?://(go%.cqmmgo%.com/forum%-[1-9][0-9]*%-[1-9][0-9]*%.html)$"] = "listing",
  ["^https?://(go%.cqmmgo%.com/piclist%-[1-9][0-9]*%-1%.html)$"] = "listing",
  ["^https?://(go%.cqmmgo%.com/newtag%-thread%-[1-9][0-9]*%-1)$"] = "listing",
  ["^https?://(go%.cqmmgo%.com/thread/lastest%?page=[1-9][0-9]*)$"] = "listing",
  ["^https?://(go%.cqmmgo%.com/board/list%-[1-9][0-9]*%.html)$"] = "listing",
  ["^https?://(go%.cqmmgo%.com/r/82/[a-zA-Z0-9_%-]+%.html)$"] = "listing",
  ["^https?://([^%.]+%.citysbs%.com/.+)$"] = "media"
}

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

kill_grab = function(item)
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

read_file = function(file)
  if file then
    local f = assert(io.open(file, "rb"))
    local body = f:read("*all")
    f:close()
    return body
  else
    return ""
  end
end

processed = function(url)
  if downloaded[url] or addedtolist[url] then
    return true
  end
  return false
end

discover_item = function(target, item)
  if item ~= item_name and not target[item] then
    target[item] = true
    return true
  end
  return false
end

percent_encode_url = function(newurl)
  return string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b < 32 or b > 126 then
      return string.format("%%%02X", b)
    end
    return c
  end)
end

find_item = function(url)
  for pattern, type_ in pairs(item_patterns) do
    local value, tid, pid = string.match(url, pattern)
    if value then
      if tid then
        if pid and string.len(value) >= 8 then
          type_ = "board"
        end
        value = value .. ":" .. tid
      elseif type_ == "media"
        and (
          string.match(value, "^[^%?]+%.mp4$")
          or string.match(value, "^[^%?]+%.mp4%.png$")
        ) then
        value = string.gsub(value, "^attv1%.citysbs%.com/chongqing/", "att2.citysbs.com/chongqing/")
      end
      return {
        ["value"]=value,
        ["type"]=type_
      }
    end
  end
end

finish_item = function()
  if not abortgrab and context["incomplete"] then
    abort_item()
  end
end

set_item = function(url)
  if ids[url] then
    return nil
  end
  local found = find_item(url)
  if found then
    local new_item_type = found["type"]
    local new_item_value = found["value"]
    local new_item_name = new_item_type .. ":" .. new_item_value
    if new_item_name ~= item_name then
      finish_item()
      ids = {}
      context = {}
      item_value = new_item_value
      item_type = new_item_type
      ids[url] = true
      ids[item_value] = true
      abortgrab = false
      tries = 0
      retry_url = false
      item_name = new_item_name
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url, parent)
  if parent then
    return not marker_cookie
      and string.match(parent, desktop_pattern) ~= nil
      and string.match(url, "^https://go%.cqmmgo%.com/safeRedirect_v2%.htm%?(.+)$") == parent
  end

  local lower = string.lower(url)
  if ids[url] then
    return true
  end

  for _, pattern in pairs({
    "^https?://[^%.]+%.citysbs%.com/.+/smilies/",
    "^https?://[^%.]+%.citysbs%.com/.+/bbs_attachments/smiles/",
    "^https?://[^%.]+%.citysbs%.com/.-,https?://",
    "^https?://schema%.org/"
  }) do
    if string.match(lower, pattern) then
      return false
    end
  end

  local found = find_item(url)
  if found then
    local new_item = found["type"] .. ":" .. found["value"]
    if new_item ~= item_name then
      discover_item(discovered_items, percent_encode_url(new_item))
    end
    return false
  end

  if not (
    string.match(lower, "^https?://[^/]*%.cqmmgo%.com/")
    or string.match(lower, "^https?://cqmmgo%.com/")
    or string.match(lower, "^https?://[^%.]+%.citysbs%.com/")
  ) then
    discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))
    return false
  end

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

decode_codepoint = function(newurl)
  newurl = string.gsub(
    newurl, "\\[uU]([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])",
    function(s)
      return utf8.char(tonumber(s, 16))
    end
  )
  return newurl
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  local html = nil

  downloaded[url] = true

  if abortgrab then
    return {}
  end

  local original = string.match(url, "^https://go%.cqmmgo%.com/safeRedirect_v2%.htm%?(.+)$")
  if original then
    return {{
      ["url"]=original,
      ["method"]="GET",
      ["body_data"]="",
      ["headers"]={
        ["Cookie"]=marker_cookie
      }
    }}
  end

  local fid, tid = string.match(item_value, "^([0-9]+):([0-9]+)$")

  local function fix_case(newurl)
    if not string.match(newurl, "^https?://[^/]") then
      return newurl
    end
    if string.match(newurl, "^https?://[^/]+$") then
      newurl = newurl .. "/"
    end
    local a, b = string.match(newurl, "^(https?://[^/]+/)(.*)$")
    return string.lower(a) .. b
  end

  local function check(newurl, body_data)
    if not newurl then
      newurl = ""
    end
    newurl = html_entities.decode(decode_codepoint(newurl))
    newurl = string.gsub(newurl, "\\/", "/")
    newurl = string.match(newurl, "^%s*(.-)%s*$")
    newurl = fix_case(newurl)
    local path, suffix = string.match(newurl, "^(https?://[^%.]+%.citysbs%.com/[^%?#]*)(.*)$")
    if path and string.match(path, "/%.%.?/") then
      newurl = urlparse.absolute(url, path) .. suffix
    end
    if not string.match(newurl, "^https?://[^/#%?]")
      or string.match(newurl, "[%s\\\"<>]") then
      return nil
    end
    local url = string.match(newurl, "^([^#]+)")
    local url_ = url
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end
    if string.match(url_, "^https://go%.cqmmgo%.com/[a-z]+/post/getsecondlist$") then
      if not body_data then
        return nil
      end
      ids[url_] = true
    end
    local key = ((body_data and "POST") or "GET") .. "\0" .. url_ .. "\0" .. (body_data or "")
    if not processed(key)
      and (body_data or not processed(url_))
      and allowed(url_) then
      local url_data = {
        url=url_,
        headers={}
      }
      if string.match(url_, "^https?://go%.cqmmgo%.com/wap/")
        or string.match(url_, "SecondPostList%?") then
        url_data["headers"]["User-Agent"] = "Mozilla/5.0 (Android 15; Mobile; rv:161.0) Gecko/161.0 Firefox/161.0"
      elseif marker_cookie and string.match(url_, desktop_pattern) then
        url_data["headers"]["Cookie"] = marker_cookie
      end
      if body_data then
        url_data["body_data"] = body_data
        url_data["method"] = "POST"
        url_data["headers"]["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8"
        url_data["headers"]["Origin"] = "https://go.cqmmgo.com"
        url_data["headers"]["Referer"] = "https://go.cqmmgo.com/" .. string.format(discussion_paths[item_type], fid, tid, 1)
        url_data["headers"]["X-Requested-With"] = "XMLHttpRequest"
      end
      table.insert(urls, url_data)
      addedtolist[key] = true
      if not body_data then
        addedtolist[url_] = true
        addedtolist[url] = true
      end
      return true
    end
  end

  local function checknewurl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^https?:////") then
      check((string.gsub(newurl, ":////", "://")))
    elseif string.match(newurl, "^https?://") then
      check(newurl)
    elseif string.match(newurl, "^https?:\\/\\?/") then
      check((string.gsub(newurl, "\\", "")))
    elseif string.match(newurl, "^\\/\\/") then
      checknewurl((string.gsub(newurl, "\\", "")))
    elseif string.match(newurl, "^//") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^\\/") then
      checknewurl((string.gsub(newurl, "\\", "")))
    elseif string.match(newurl, "^/") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^%.%./") then
      if string.match(url, "^https?://[^/]+/[^/]+/") then
        check(urlparse.absolute(url, newurl))
      else
        checknewurl(string.match(newurl, "^%.%.(/.+)$"))
      end
    elseif string.match(newurl, "^%./") then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function checknewshorturl(newurl)
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    newurl = string.gsub(newurl, " ", "%%20")
    if string.match(newurl, "^%?") then
      check(urlparse.absolute(url, newurl))
    elseif not (
      string.match(newurl, "^https?:\\?/\\?//?/?")
      or string.match(newurl, "^[/\\]")
      or string.match(newurl, "^%./")
      or string.match(newurl, "^[jJ]ava[sS]cript:")
      or string.match(newurl, "^[mM]ail[tT]o:")
      or string.match(newurl, "^vine:")
      or string.match(newurl, "^android%-app:")
      or string.match(newurl, "^ios%-app:")
      or string.match(newurl, "^data:")
      or string.match(newurl, "^irc:")
      or string.match(newurl, "^%${")
    ) then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function force_check(newurl)
    ids[newurl] = true
    return check(newurl)
  end

  if allowed(url) and status_code < 300 then
    if item_type == "media" then
      if string.match(url, "^https://att2%.citysbs%.com/chongqing/")
        and (
          string.match(url, "^[^%?]+%.mp4$")
          or string.match(url, "^[^%?]+%.mp4%.png$")
        ) then
        local newurl = string.gsub(url, "^https://att2%.", "https://attv1.")
        force_check(newurl)
      end
      return urls
    end
    html = read_file(file)
    local api = string.match(url, "^https://go%.cqmmgo%.com/api/")
    local mobile = string.match(url, "^https?://go%.cqmmgo%.com/wap/")
    local desktop = string.match(url, desktop_pattern)
    if desktop then
      local link = string.match(html, "(<a [^>]-class=\"page%-next\"[^>]*>)")
      if link then
        local href = string.match(link, "href=\"([^\"]+)\"")
        local newurl = href and urlparse.absolute(url, href)
        if not newurl
          or string.match(newurl, desktop_pattern) ~= desktop
          or not force_check(newurl) then
          abort_item()
        end
      end
    elseif tid
      and not mobile
      and not string.match(url, "SecondPostList%?") then
      local form = "tid=" .. tid
        .. "&pid=%s"
        .. "&page=%d"
        .. "&perPage=15"
        .. "&fid=" .. fid
      if string.match(url, "/post/getsecondlist$") then
        local pid = string.match(html, "\"parentPid\"%s*:%s*([0-9]+)")
        local info = cjson_safe.decode(html)["data"]["pageInfo"]
        local endpoint = "getSecondPostList"
        if item_type == "board" then
          endpoint = "getBoardSecondPostList"
        end
        force_check(
          "https://go.cqmmgo.com/api/app/" .. endpoint
            .. "?tid=" .. tid
            .. "&pid=" .. pid
            .. "&bid=" .. fid
            .. "&fid=" .. fid
            .. "&page=" .. tostring(info["currentPage"])
            .. "&perPage=15"
            .. "&SOURCE=browser"
        )
        if info["currentPage"] < info["maxPage"] then
          check(url, string.format(form, pid, info["currentPage"] + 1))
        end
      else
        local info = cjson_safe.decode(html)["page_info"]
        local page = tonumber(info["current_page"])
        if page < tonumber(info["max_page"]) then
          local newurl = string.gsub(url, "&page=[0-9]+&", "&page=" .. tostring(page + 1) .. "&")
          force_check(newurl)
        else
          force_check("https://go.cqmmgo.com/" .. string.format(discussion_paths[item_type], fid, tid, 1))
        end
        for _, post in ipairs(info["items"]) do
          local total = nil
          local preview_size = 0
          if type(post) == "table" then
            if item_type == "thread" and type(post["attachments"]) == "table" then
              for _, image in ipairs(post["attachments"]) do
                if type(image) == "string"
                  and string.match(image, "data%-source=\"attach\"") then
                  local path, name = string.match(image, "src=\"https?://att3%.citysbs%.com/m480x/(chongqing/[^\"%?]+/)middle_([^\"/%?]+)\"")
                  if path then
                    check("https://att2.citysbs.com/" .. path .. "middle_" .. name)
                    check("https://att3.citysbs.com/no/" .. path .. "middle_" .. name)
                    check("https://att2.citysbs.com/" .. path .. name)
                  end
                end
              end
            end
            total = tonumber(post["second_post_count"])
            if type(post["second_post_list"]) == "table" then
              preview_size = #post["second_post_list"]
            end
          end
          if not total then
            context["incomplete"] = true
          elseif total > preview_size then
            local pid = post["pid"]
            if preview_size > 0
              and total > 5
              and type(pid) == "string"
              and string.match(pid, "^[1-9][0-9]*$") then
              check("https://go.cqmmgo.com/" .. item_type .. "/post/getsecondlist", string.format(form, pid, 1))
            else
              context["incomplete"] = true
            end
          end
        end
        local mobile_url = "https://go.cqmmgo.com/wap/" .. string.format(discussion_paths[item_type], fid, tid, page)
        force_check(mobile_url)
        if page == 1 and item_type == "thread" then
          local newurl = string.gsub(mobile_url, "%.html$", "-1.html")
          force_check(newurl)
        end
      end
    elseif item_type == "listing" then
      if string.match(url, "/wap/board/page%?") then
        local data = cjson_safe.decode(html)["data"]
        html = data["content"]
        if data["currentPage"] < data["maxPage"] then
          local newurl = string.gsub(url, "&page=[0-9]+$", "&page=" .. tostring(data["currentPage"] + 1))
          force_check(newurl)
        end
      elseif mobile then
        local link = string.match(html, "(<a [^>]-ttname=\"wap_pagelist_pagedown\"[^>]*>)")
        local bid = string.match(url, "/wap/board%-([0-9]+)%-1%.html$")
        local last = tonumber(string.match(html, "var threadMaxPage%s*=%s*([0-9]+)"))
        if link then
          local href = string.match(link, "href=\"([^\"]+)\"")
          local newurl = href and urlparse.absolute(url, href)
          if newurl
            and string.match(newurl, "^(.+%-)[0-9]+%.html") == string.match(url, "^(.+%-)[0-9]+%.html") then
            force_check(newurl)
          end
        elseif bid and last and last > 1 then
          force_check("https://go.cqmmgo.com/wap/board/page?bid=" .. bid .. "&page=2")
        end
      elseif api then
        if context["max_page"] then
          local id = string.match(url, "%?[fb]id=([0-9]+)&page=1&")
          local section = "forum"
          if string.match(url, "/api/board/") then
            section = "board"
          end
          force_check("https://go.cqmmgo.com/wap/" .. section .. "-" .. id .. "-1.html")
          for number = 2, context["max_page"] do
            local newurl = string.gsub(url, "&page=1&", "&page=" .. tostring(number) .. "&")
            check(newurl)
          end
        end
      elseif context["max_page"] then
        local base = string.match(url, "^(.+)%-1%.html$")
          or string.match(url, "^(.+)%.html$")
        for number = 2, context["max_page"] do
          check(base .. "-" .. tostring(number) .. ".html")
        end
        local forum = string.match(item_value, "^go%.cqmmgo%.com/forum%-([0-9]+)%-1%.html$")
        if forum then
          check(
            "https://go.cqmmgo.com/api/thread/getThreadPage"
              .. "?fid=" .. forum
              .. "&page=1"
              .. "&perPage=30"
              .. "&orderBy=createdAt"
              .. "&listType=all"
              .. "&withoutStick=true"
              .. "&onlyStick=false"
              .. "&SOURCE=browser"
          )
        end
      elseif string.match(item_value, "^go%.cqmmgo%.com/board/list") then
        for bid in string.gmatch(html, "class=\"form%-bd%-unit\" data%-bid=\"([1-9][0-9]*)\"") do
          check(
            "https://go.cqmmgo.com/api/board/getBoardThreadList"
              .. "?bid=" .. bid
              .. "&page=1"
              .. "&perPage=10"
              .. "&SOURCE=browser"
          )
        end
      end
    end
    if item_type ~= "listing" or api then
      if string.match(content_type, "^application/json") then
        html = string.gsub(html, "\\\"", "\"")
      end
      local media = string.gsub(decode_codepoint(html), "\\/", "/")
      media = string.gsub(media, ",(https?://)", " %1")
      for newurl in string.gmatch(media, "(//[^%.]+%.citysbs%.com/[^%s\"'<>\\%[%]]+)") do
        checknewurl(newurl)
      end
      if mobile then
        for images in string.gmatch(media, "%.extractImgs=%[([^%]]+)%]") do
          for path in string.gmatch(images, "\"https?://att3%.citysbs%.com/m480x/([^\"]+)\"") do
            check("https://att3.citysbs.com/no/" .. path)
          end
        end
      end
    end

    if html then
      for quote, quoted in pairs({
        ["\""]=string.gsub(html, "&[qQ][uU][oO][tT];", "\""),
        ["'"]=string.gsub(html, "&#039;", "'")
      }) do
        for newurl in string.gmatch(quoted, "([^" .. quote .. "]+)") do
          checknewurl(newurl)
        end
        for _, attribute in pairs({"href", "src", "data-src"}) do
          for newurl in string.gmatch(html, "[^%-]" .. string.gsub(attribute, "%-", "%%-") .. "=" .. quote .. "([^" .. quote .. "]+)" .. quote) do
            checknewshorturl(newurl)
          end
        end
      end
      for newurl in string.gmatch(html, "url%(%s*(.-)%s*%)") do
        newurl = string.gsub(html_entities.decode(newurl), "^[\"'](.-)[\"']$", "%1")
        checknewurl(newurl)
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, "<link>(.-)</link>") do
        check(string.match(newurl, "^%s*<!%[CDATA%[(.-)%]%]>%s*$") or newurl)
      end
      html = string.gsub(html, "&gt;", ">")
      html = string.gsub(html, "&lt;", "<")
      for newurl in string.gmatch(html, ">%s*([^<%s]+)") do
        checknewurl(newurl)
      end
    end
  end

  return urls
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local headers = http_stat["response_headers"]["headers"]
  status_code = http_stat["statcode"]
  content_type = headers["content-type"] and string.lower(headers["content-type"][1]) or ""
  set_item(url["url"])

  url_count = url_count + 1
  io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
  io.stdout:flush()

  logged_response = true
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    print("Not writing to WARC.")
    return false
  end

  retry_url = true

  local current_url = url["url"]
  local newloc = http_stat["newloc"]
  if status_code == 302 and newloc and allowed(newloc, current_url) then
    ids[newloc] = true
    retry_url = false
    tries = 0
    return false
  end

  if http_stat["res"] < 0
    or status_code ~= 200
    or http_stat["len"] == 0
    or (
      http_stat["contlen"] >= 0
      and http_stat["len"] ~= http_stat["contlen"]
    ) then
    return false
  end

  local body = item_type ~= "media" and read_file(http_stat["local_file"])
  local page = string.match(current_url, "&page=([0-9]+)&")
  if item_type == "media" then
    local path = string.match(current_url, "^([^%?]+)")
    if string.match(path, "%.mp4$") then
      local mime = string.match(content_type, "^([^;]*)")
      if not string.match(mime, "^video/mp4%s*$") then
        return false
      end
    elseif not string.match(content_type, "^image/") then
      return false
    end
  elseif string.match(current_url, "^https://go%.cqmmgo%.com/safeRedirect_v2%.htm%?(.+)$") then
    local name, value = string.match(body, "MARKER_COOKIE%s*=%s*{%s*name:%s*\"([a-zA-Z0-9_]+)\",%s*value:%s*\"([a-zA-Z0-9_]+)\"")
    if not name then
      abort_item()
      return false
    end
    marker_cookie = name .. "=" .. value
    retry_url = false
    tries = 0
    return false
  elseif string.match(current_url, "/wap/board/page%?") then
    local data = cjson_safe.decode(body)
    local info = type(data) == "table" and data["data"]
    if type(info) ~= "table"
      or data["success"] ~= true
      or info["currentPage"] ~= tonumber(string.match(current_url, "&page=([0-9]+)$"))
      or type(info["maxPage"]) ~= "number"
      or type(info["content"]) ~= "string"
      or not string.match(info["content"], "%-thread%-[0-9]+%-") then
      return false
    end
  elseif string.match(current_url, "/wap/") then
    if item_type == "listing" then
      local current = string.match(body, "placeholder=\"([0-9]+)/[0-9]+\"")
      if not string.match(body, "%-thread%-[0-9]+%-")
        or (current and current ~= string.match(current_url, "%-([0-9]+)%.html"))
        or not string.match(body, "</html>") then
        return false
      end
    elseif not string.match(body, "window%.__NUXT__.-threadComment:")
      or string.match(body, "THREAD_MSG:%s*\"[^\"]")
      or not string.match(body, "</html>") then
      return false
    end
  elseif item_type == "listing" and not page then
    local pager = string.match(body, "class=\"page%-mod fr\">(.-)</div>") or ""
    local current = string.match(pager, "name=\"pageNumber\" value=\"([0-9]+)\"")
      or string.match(pager, "<strong>([0-9]+)</strong>")
    local path = string.match(item_value, "^[^/]+/([^%.]+)")
    if current ~= (string.match(path, "[%-=]([0-9]+)$") or "1")
      or not string.match(body, "</html>") then
      return false
    end
    local paginate = string.match(path, "^forum%-")
      or string.match(path, "^r/82/")
    if current == "1" and paginate then
      local last = string.match(pager, "name=\"maxpage\" value=\"([1-9][0-9]*)\"")
        or string.match(pager, "class=\"page%-last\" data%-page=\"([1-9][0-9]*)\"")
      if not last then
        return false
      end
      context["max_page"] = tonumber(last)
    end
  elseif string.match(current_url, desktop_pattern) then
    if not string.match(body, "</html>")
      or not (
        string.match(body, "itemprop=\"post\"")
        or string.match(body, "itemprop=\"replyPost\"")
      ) then
      return false
    end
  elseif string.match(content_type, "^application/json") then
    local data = cjson_safe.decode(body)
    if type(data) ~= "table" then
      return false
    end
    local mobile_replies = string.match(current_url, "SecondPostList%?")
    if data["error"]
      or (
        not mobile_replies
        and data["success"] == false
      ) then
      abort_item()
      return false
    end
    if item_type == "listing" then
      local rows = data["board_thread_list"] or data["thread_list"]
      if data["code"] ~= "1"
        or data["page"] ~= page
        or type(rows) ~= "table"
        or #rows == 0 then
        return false
      end
      if page == "1" then
        local last = tonumber(data["total_page"])
        local count = tonumber(data["total_count"])
        if data["thread_list"] and count then
          last = math.ceil(count / 30)
        end
        if not last or last < 1 then
          return false
        end
        context["max_page"] = last
      end
    elseif mobile_replies then
      local info = data["page_info"]
      if data["code"] ~= "1"
        or type(info) ~= "table"
        or tonumber(info["current_page"]) ~= tonumber(page)
        or type(info["items"]) ~= "table"
        or #info["items"] == 0 then
        return false
      end
    elseif string.match(current_url, "/post/getsecondlist$") then
      local pid, requested = string.match(http_stat["request_body"], "&pid=([0-9]+)&page=([0-9]+)&")
      local info = type(data["data"]) == "table" and data["data"]["pageInfo"]
      if data["success"] ~= true
        or type(info) ~= "table"
        or info["currentPage"] ~= tonumber(requested)
        or type(info["maxPage"]) ~= "number"
        or info["maxPage"] < info["currentPage"]
        or string.match(body, "\"parentPid\"%s*:%s*([0-9]+)") ~= pid then
        return false
      end
    else
      local fid, tid = string.match(item_value, "^([0-9]+):([0-9]+)$")
      local expected_code = "0"
      if item_type == "board" then
        expected_code = "1"
      end
      local info = data["page_info"]
      local max_page = type(info) == "table" and tonumber(info["max_page"])
      page = tonumber(page)
      if data["code"] ~= expected_code
        or not max_page
        or max_page < page
        or tonumber(info["current_page"]) ~= page
        or type(info["items"]) ~= "table"
        or (
          page == max_page
          and #info["items"] == 0
        ) then
        return false
      end
      local first = info["items"][1]
      if page == 1 then
        local message = type(first) == "table" and first["message"]
        if type(message) ~= "string"
          or (
            not string.match(message, "[^%s]")
            and first["status"] ~= "-101"
            and first["status"] ~= "-9"
          ) then
          return false
        end
      end
      local owner = data["owner_thread"] or first
      local owner_fid = type(owner) == "table" and owner["fid"]
      if owner_fid ~= fid then
        if item_type == "thread"
          and type(owner_fid) == "string"
          and owner["tid"] == tid then
          allowed("https://go.cqmmgo.com/" .. string.format(discussion_paths["thread"], owner_fid, tid, 1))
          abort_item()
        end
        return false
      end
    end
  else
    return false
  end

  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]
  set_item(url["url"])

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
    retry_url = true
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  if not item_name then
    error("No item name found.")
  end

  local delay = 0
  if item_type ~= "media" then
    delay = 2 * concurrency
    os.execute("sleep " .. tostring(delay))
  end

  if abortgrab then
    abort_item()
    return wget.actions.EXIT
  end

  if status_code == 0 or http_stat["res"] < 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 5
    if status_code == 403
      or status_code == 429
      or status_code == 503
      or (
        status_code >= 300
        and status_code <= 399
      ) then
      maxtries = 0
    end
    if tries > maxtries then
      io.stdout:write(" Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    local sleep_time = math.max(delay, math.random(
      math.floor(math.pow(2, tries-0.5)),
      math.floor(math.pow(2, tries))
    ))
    io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
    io.stdout:flush()
    if sleep_time > delay then
      os.execute("sleep " .. tostring(sleep_time - delay))
    end
    return wget.actions.CONTINUE
  else
    downloaded[url["url"]] = true
  end

  tries = 0

  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  finish_item()
  local function submit_backfeed(items, key)
    local tries = 0
    local maxtries = 5
    while tries < maxtries do
      if killgrab then
        return false
      end
      local body, code, headers, status = https.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs." .. tostring(code) .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(math.pow(2, tries)))
      tries = tries + 1
    end
    kill_grab()
    error()
  end

  local file = io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w")
  for url, _ in pairs(bad_items) do
    file:write(url .. "\n")
  end
  file:close()
  for key, data in pairs({
    ["cqmmgo-7p1yvjxz8419bn4c"] = discovered_items,
    ["urls-inpurdpd71qgp8aq"] = discovered_outlinks
  }) do
    print("queuing for", string.match(key, "^(.+)%-"))
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      print("found item", item)
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
