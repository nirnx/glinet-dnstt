-- Implementation of the panel's "dnstt" rpc object: settings, service control
-- and status of the dnstt client. /usr/lib/oui-httpd/rpc/dnstt runs this file
-- for every call, inside an nginx worker, so `ngx` and the oui modules are there.

local uci = require "uci"
local cjson = require "cjson"
local ubus = require "oui.ubus"
local fs = require "oui.fs"

local M = {}

local CONFIG = "dnstt"
local SECTION = "main"
local INIT = "/etc/init.d/dnstt"
local PROG = "/usr/bin/dnstt-client"
local TAILSCALE = "/usr/sbin/tailscale"
local RESOLVEIP = "/usr/bin/resolveip"
local IPTABLES = "/usr/sbin/iptables"
local TS_CHAIN = "dnstt_ts" -- the init script's chain for Tailscale mode
local LOG_LINES = 40

-- dnstt needs at least 80 bytes of payload per query name; a zone longer than
-- this leaves less and the client refuses to start.
local MAX_DOMAIN_LEN = 100

local DEFAULT_PORT = { dot = "853", udp = "53" }

local function fail(msg)
    return { err_code = -1, err_msg = msg }
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Run a command without a shell (argv table), optionally returning its stdout.
local function exec(argv, want_output)
    local pipe = ngx.pipe or require "ngx.pipe"
    local proc = pipe.spawn(argv)
    if not proc then return "" end
    local out = want_output and proc:stdout_read_all() or ""
    proc:wait()
    return out or ""
end

-- A DNS name or IPv4 literal: dot-separated labels of letters, digits, hyphens.
local function valid_host(host)
    if #host == 0 or #host > 253 then return false end
    for label in (host .. "."):gmatch("([^.]*)%.") do
        if #label == 0 or #label > 63 or not label:match("^[%w%-]+$")
            or label:sub(1, 1) == "-" or label:sub(-1) == "-" then
            return false
        end
    end
    return true
end

local function valid_port(port)
    port = tonumber(port)
    return port ~= nil and port == math.floor(port) and port >= 1 and port <= 65535
end

local function is_ipv6(s)
    local _, colons = s:gsub(":", "")
    return colons >= 2 and s:match("^[%x:]+$") ~= nil
end

-- Normalise "host", "host:port", "v6", "[v6]" or "[v6]:port" to the "host:port"
-- / "[v6]:port" form Go's dialer wants. Returns nil when it is none of those.
local function hostport(s, default_port)
    local host, port = s:match("^%[(.+)%]:(%d+)$")
    if not host then host = s:match("^%[(.+)%]$") end
    if host then
        if not is_ipv6(host) then return nil end
    elseif is_ipv6(s) then
        host = s
    end
    if host then
        port = port or default_port
        return valid_port(port) and ("[" .. host .. "]:" .. tonumber(port)) or nil
    end

    host, port = s:match("^([^:]+):(%d+)$")
    if not host then host, port = s, default_port end
    if not valid_host(host) or not valid_port(port) then return nil end
    return host .. ":" .. tonumber(port)
end

local function valid_doh_url(url)
    if #url > 255 or url:find("[%s%c\"'\\]") then return false end
    local authority = url:match("^https://([^/?#]+)")
    return authority ~= nil and hostport(authority, "443") ~= nil
end

local function read_config(c)
    return {
        enabled = c:get(CONFIG, SECTION, "enabled") == "1",
        transport = c:get(CONFIG, SECTION, "transport") or "doh",
        resolver = c:get(CONFIG, SECTION, "resolver") or "",
        domain = c:get(CONFIG, SECTION, "domain") or "",
        pubkey = c:get(CONFIG, SECTION, "pubkey") or "",
        port = tonumber(c:get(CONFIG, SECTION, "port")) or 7000,
        lan = c:get(CONFIG, SECTION, "lan") == "1",
        tailscale = c:get(CONFIG, SECTION, "tailscale") == "1",
        ts_host = c:get(CONFIG, SECTION, "ts_host") or "",
    }
end

local function json_decode(text)
    local ok, value = pcall(cjson.decode, text)
    return ok and type(value) == "table" and value or nil
end

-- Where this router's Tailscale client finds its control server, for the
-- "Tailscale through the tunnel" mode: host, port and current IPv4 addresses.
-- The mode can only work when that one server is all Tailscale needs to reach,
-- which is the case for a self-hosted control server (Headscale) whose built-in
-- DERP relay is the only relay of the tailnet. Returns nil and a message when
-- it is not.
--
-- `known` is what an earlier save stored. Its addresses are kept for as long
-- as the host is the same: the moment this mode is needed is typically on a
-- network that answers DNS badly or not at all, and that must neither block
-- saving nor replace good addresses with a captive portal's. Switching the
-- mode off and on again looks the addresses up afresh.
local function tailscale_control(known)
    if not fs.access(TAILSCALE) then
        return nil, "Tailscale is not installed on this router"
    end

    local prefs = json_decode(exec({ TAILSCALE, "debug", "prefs" }, true))
    local url = prefs and prefs.ControlURL
    if type(url) ~= "string" or url == "" then
        return nil, "could not read Tailscale's settings; is Tailscale enabled?"
    end
    local authority = url:match("^https://([^/?#]+)")
    local hp = authority and hostport(authority, "443")
    if not hp or hp:sub(1, 1) == "[" then
        return nil, "Tailscale's control server has to be an https:// host name, found " .. url
    end
    local host, port = hp:match("^(.+):(%d+)$")
    host = host:lower()
    if host:match("%.tailscale%.com$") then
        return nil, "this needs a self-hosted control server (Headscale); " ..
            "Tailscale's own service uses relays the tunnel cannot reach"
    end

    -- every relay of the tailnet has to be that same server
    local map = json_decode(exec({ TAILSCALE, "debug", "derp-map" }, true))
    for _, region in pairs(map and type(map.Regions) == "table" and map.Regions or {}) do
        for _, node in ipairs(type(region) == "table" and type(region.Nodes) == "table" and region.Nodes or {}) do
            local relay = tostring(node.HostName or ""):lower()
            local relay_port = tonumber(node.DERPPort) or 443
            if relay ~= host or relay_port ~= tonumber(port) then
                return nil, "the tailnet also uses the relay " .. relay .. ":" .. relay_port ..
                    ", which the tunnel to " .. host .. ":" .. port .. " cannot reach"
            end
        end
    end

    local addrs = {}
    if known and known.host == host and known.port == port and #known.addrs > 0 then
        addrs = known.addrs
    elseif host:match("^%d+%.%d+%.%d+%.%d+$") then
        addrs[1] = host
    else
        for addr in exec({ RESOLVEIP, "-4", "-t", "5", host }, true):gmatch("%d+%.%d+%.%d+%.%d+") do
            addrs[#addrs + 1] = addr
        end
    end
    if #addrs == 0 then
        return nil, "could not look up the address of " .. host
    end

    return { host = host, port = port, addrs = addrs }
end

-- Lines the service wrote to the system log, oldest first: the init script
-- logs as "dnstt", procd tags the client's stderr as "dnstt-client[pid]".
local function read_log()
    local lines = {}
    local out = exec({ "/sbin/logread", "-e", "dnstt" }, true)
    for line in out:gmatch("[^\r\n]+") do
        -- "Sun Dec  6 13:40:49 2026 daemon.err dnstt-client[123]: message"
        local time, tag, msg = line:match("^%a+%s+%a+%s+%d+%s+(%d+:%d+:%d+)%s+%d+%s+%S+%s+(%S-):%s(.*)$")
        if tag and (tag == "dnstt" or tag:match("^dnstt%-client%[%d+%]$")) then
            -- the client prefixes its own UTC date and time; one clock is enough
            msg = msg:gsub("^%d+/%d+/%d+ %d+:%d+:%d+ ", "")
            lines[#lines + 1] = time .. "  " .. msg
        end
    end
    local tail = {}
    for i = math.max(1, #lines - LOG_LINES + 1), #lines do
        tail[#tail + 1] = lines[i]
    end
    return tail
end

--[[
    @method-type: call
    @method-name: get_config
    @method-desc: Get the dnstt client settings

    @out bool     enabled      Run the client
    @out string   transport    doh | dot | udp
    @out string   resolver     DoH URL, or host:port; empty with udp = upstream DNS server
    @out string   domain       Tunnel zone delegated to the dnstt server
    @out string   pubkey       Server public key (64 hex digits)
    @out number   port         Local TCP port forwarded into the tunnel
    @out bool     lan          Listen on the LAN address instead of 127.0.0.1
    @out bool     tailscale    Send this router's Tailscale through the tunnel
    @out string   ts_host      Tailscale control server found when that was saved
    @out bool     installed    Whether the dnstt-client binary is present
    @out bool     ts_installed Whether Tailscale is present on the router
--]]
function M.get_config()
    local cfg = read_config(uci.cursor())
    cfg.installed = fs.access(PROG) and true or false
    cfg.ts_installed = fs.access(TAILSCALE) and true or false
    return cfg
end

--[[
    @method-type: call
    @method-name: set_config
    @method-desc: Validate and store the settings, then apply them to the service

    @in  bool     enabled
    @in  string   transport
    @in  string   resolver
    @in  string   domain
    @in  string   pubkey
    @in  number   port
    @in  bool     lan
    @in  bool     ?tailscale

    @out number   ?err_code    -1: a value was rejected
    @out string   ?err_msg     Which one, and why
--]]
function M.set_config(params)
    params = params or {}

    if type(params.enabled) ~= "boolean" then return fail("invalid enabled") end
    if params.lan ~= nil and type(params.lan) ~= "boolean" then return fail("invalid lan") end
    if params.tailscale ~= nil and type(params.tailscale) ~= "boolean" then return fail("invalid tailscale") end

    local enabled = params.enabled
    local lan = params.lan and true or false
    local tailscale = params.tailscale and true or false
    local transport = trim(params.transport)
    local resolver = trim(params.resolver)
    local domain = trim(params.domain):lower():gsub("%.$", "")
    local pubkey = trim(params.pubkey):lower()
    local port = tonumber(params.port)

    if transport == "doh" then
        -- A disabled client may be saved half-configured; an enabled one may not.
        if resolver ~= "" or enabled then
            if not valid_doh_url(resolver) then
                return fail("DoH resolver must be an https:// URL, e.g. https://cloudflare-dns.com/dns-query")
            end
        end
    elseif transport == "dot" or transport == "udp" then
        if resolver ~= "" then
            resolver = hostport(resolver, DEFAULT_PORT[transport])
            if not resolver then
                return fail("resolver must be host:port, e.g. " ..
                    (transport == "dot" and "dns.google:853" or "192.0.2.53:53"))
            end
        elseif transport == "dot" and enabled then
            return fail("DoT needs a resolver, e.g. dns.google:853")
        end
    else
        return fail("transport must be doh, dot or udp")
    end

    if domain ~= "" or enabled then
        if not valid_host(domain) or not domain:find(".", 1, true) then
            return fail("tunnel domain must be a DNS name, e.g. t.example.com")
        end
        if #domain > MAX_DOMAIN_LEN then
            return fail("tunnel domain is too long for dnstt (at most " .. MAX_DOMAIN_LEN .. " characters)")
        end
    end

    if pubkey ~= "" or enabled then
        if #pubkey ~= 64 or not pubkey:match("^%x+$") then
            return fail("server public key must be 64 hex digits")
        end
    end

    -- the client runs unprivileged, so it cannot bind a port below 1024
    if not valid_port(port) or port < 1024 then
        return fail("local port must be between 1024 and 65535")
    end

    -- Looked up now, while saving, so that a problem is reported to the person
    -- at the panel and the service never has to ask Tailscale or DNS itself.
    local c = uci.cursor()
    local was_tailscale = c:get(CONFIG, SECTION, "tailscale") == "1"

    local control
    if tailscale then
        local known
        if was_tailscale then
            local addrs = c:get(CONFIG, SECTION, "ts_addr")
            known = {
                host = c:get(CONFIG, SECTION, "ts_host") or "",
                port = c:get(CONFIG, SECTION, "ts_port") or "",
                addrs = type(addrs) == "table" and addrs or { addrs },
            }
        end
        local err
        control, err = tailscale_control(known)
        -- Tailscale not answering right now is no reason to lose a working setup
        if not control and known and known.host ~= "" and #known.addrs > 0 then
            control = known
        end
        if not control then return fail("Tailscale through the tunnel: " .. err) end
    end

    if not c:get(CONFIG, SECTION) then
        c:set(CONFIG, SECTION, "dnstt")
    end
    -- uci has no empty option values: an unset one is simply absent
    local function store(option, value)
        if value == "" then
            c:delete(CONFIG, SECTION, option)
        else
            c:set(CONFIG, SECTION, option, value)
        end
    end
    store("enabled", enabled and "1" or "0")
    store("transport", transport)
    store("resolver", resolver)
    store("domain", domain)
    store("pubkey", pubkey)
    store("port", tostring(port))
    store("lan", lan and "1" or "0")
    store("tailscale", tailscale and "1" or "0")
    store("ts_host", control and control.host or "")
    store("ts_port", control and control.port or "")
    if control then
        c:set(CONFIG, SECTION, "ts_addr", control.addrs)
    else
        c:delete(CONFIG, SECTION, "ts_addr")
    end
    c:commit(CONFIG)

    -- procd compares the new command line with the running one: it restarts
    -- the client if anything changed and stops it if it is now disabled.
    -- Leaving Tailscale mode needs a real restart: Tailscale's connections
    -- that already run through the tunnel only end when the client does.
    exec({ INIT, (was_tailscale and not tailscale) and "restart" or "reload" })

    return { ok = true }
end

--[[
    @method-type: call
    @method-name: get_status
    @method-desc: Whether the client runs, what it was started with, and its recent log

    @out bool     running
    @out number   ?pid
    @out string   ?listen      Local address the client accepts connections on
    @out string   ?resolver    Resolver in use (the detected one in udp auto mode)
    @out bool     ts_active    Tailscale is being sent through the tunnel right now
    @out array    log          Recent log lines, oldest first
--]]
function M.get_status()
    local status = { running = false }

    local services = ubus.call("service", "list", { name = "dnstt" }) or {}
    local instances = services.dnstt and services.dnstt.instances or {}
    for _, inst in pairs(instances) do
        if inst.running then
            local cmd = inst.command or {}
            status.running = true
            status.pid = inst.pid
            -- dnstt-client -<transport> <resolver> -pubkey <key> <domain> <listen>
            status.resolver = cmd[3]
            status.listen = cmd[#cmd]
        end
    end

    -- the init script's nat chain exists exactly while Tailscale mode is applied
    status.ts_active = false
    if status.running and uci.cursor():get(CONFIG, SECTION, "tailscale") == "1" then
        local rules = exec({ IPTABLES, "-w", "-t", "nat", "-S", TS_CHAIN }, true)
        status.ts_active = rules:find("DNAT", 1, true) ~= nil
    end

    status.log = read_log()

    return status
end

--[[
    @method-type: call
    @method-name: restart
    @method-desc: Restart the client (opens a new tunnel session)
--]]
function M.restart()
    exec({ INIT, "restart" })
    return { ok = true }
end

return M
