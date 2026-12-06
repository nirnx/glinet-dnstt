-- Parameter whitelist for the "dnstt" rpc object, read by /usr/lib/lua/oui/rpc.lua
-- before a call reaches the handler. Without it every string falls back to the
-- core pattern '^[%w%.%s%-_:#/]-$', which rejects DoH URLs carrying a query
-- string and bracketed IPv6 resolvers.
--
-- A value refused here only earns the panel's generic "illegal parameter"
-- toast, so this gate is deliberately loose (printable ASCII, no control
-- characters): /usr/lib/oui-httpd/rpc/dnstt validates each value strictly and
-- answers with a message that says what is wrong.
local printable = "^[%w%p ]*$"

return {
    get_config = true,
    get_status = true,
    restart = true,
    set_config = {
        transport = printable,
        resolver = printable,
        domain = printable,
        pubkey = printable,
    },
}
