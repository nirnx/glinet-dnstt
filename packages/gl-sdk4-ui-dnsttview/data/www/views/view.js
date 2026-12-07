/*
 * DNSTT page for the GL.iNet admin panel (firmware 4.x: Vue 2 + Element UI).
 *
 * The panel fetches /views/gl-sdk4-ui-dnsttview.common.js and eval()s it; the
 * value of the script has to be the component, hence the single assignment
 * below. It is written as a plain render function so the package needs no
 * JavaScript toolchain. tools/build.sh fills in the strings and gzips it.
 */
module.exports = (function () {
  "use strict";

  // English strings from i18n/gl-sdk4-ui-dnsttview.en.json, inlined at build
  // time. They are the fallback when the panel has not loaded that file, which
  // is the case for every panel language other than English.
  var EN = __DNSTT_I18N_EN__;

  var DEFAULT_RESOLVER = {
    doh: "https://cloudflare-dns.com/dns-query",
    dot: "dns.google:853",
    udp: "" // empty: the upstream network's DNS server
  };
  var TRANSPORTS = ["doh", "dot", "udp"];
  var POLL_MS = 5000;

  // Colours are the panel's theme variables, so the page follows light/dark.
  var CSS =
    ".dnstt-wrapper{padding:20px 0}" +
    ".dnstt-wrapper .main{max-width:635px}" +
    ".dnstt-wrapper .dnstt-tips,.dnstt-wrapper .dnstt-status{display:flex;align-items:center;font-size:14px;padding:14px 15px;background-color:var(--info-background);color:var(--info);border-radius:5px}" +
    ".dnstt-wrapper .dnstt-tips .iconfont{font-size:14px;margin-right:14px}" +
    ".dnstt-wrapper .dnstt-tips p,.dnstt-wrapper .dnstt-status p{line-height:1.5}" +
    ".dnstt-wrapper .dnstt-status{margin-top:10px}" +
    ".dnstt-wrapper .dnstt-status.is-success{background-color:var(--secondary-background);color:var(--secondary)}" +
    ".dnstt-wrapper .dnstt-status.is-warning{background-color:var(--warning-background);color:var(--warning)}" +
    ".dnstt-wrapper .dnstt-form{list-style:none;margin:0;padding:0}" +
    ".dnstt-wrapper .dnstt-form>li{min-height:50px;display:flex;align-items:center;justify-content:space-between;padding:14px 15px;border-bottom:1px solid var(--divider);font-size:14px}" +
    ".dnstt-wrapper .dnstt-form>li.dnstt-stack{display:block}" +
    ".dnstt-wrapper .dnstt-form>li.dnstt-stack .dnstt-label{margin-bottom:8px}" +
    ".dnstt-wrapper .dnstt-label{flex:1;color:var(--text-weak)}" +
    ".dnstt-wrapper .dnstt-label .iconfont{font-size:14px}" +
    ".dnstt-wrapper .dnstt-control{min-width:160px;max-width:240px;width:60%;color:var(--text-regular);text-align:right}" +
    ".dnstt-wrapper .dnstt-control .el-select{width:100%}" +
    ".dnstt-wrapper .dnstt-mono input{font-family:ui-monospace,Menlo,Consolas,monospace;font-size:13px}" +
    ".dnstt-wrapper .dnstt-btns{display:flex;justify-content:center;align-items:center;margin-top:20px}" +
    ".dnstt-wrapper .dnstt-btns .btn-item{min-width:124px;height:36px;margin:0 6px}" +
    ".dnstt-wrapper .dnstt-log{margin-top:24px}" +
    ".dnstt-wrapper .dnstt-log-title{font-size:14px;color:var(--text-weak);margin-bottom:8px}" +
    ".dnstt-wrapper .dnstt-log pre{margin:0;padding:12px 15px;max-height:260px;overflow:auto;border:1px solid var(--divider);border-radius:5px;font:12px/1.6 ui-monospace,Menlo,Consolas,monospace;color:var(--text-regular);white-space:pre-wrap;word-break:break-all}" +
    ".dnstt-wrapper .dnstt-log-empty{font-size:14px;color:var(--text-weak)}";

  function injectStyle() {
    if (document.getElementById("dnsttview-style")) return;
    var style = document.createElement("style");
    style.id = "dnsttview-style";
    style.textContent = CSS;
    document.head.appendChild(style);
  }

  // The panel's JSON-RPC helper. It swaps the first parameter for the session
  // token and resolves with the method's result; a result carrying err_msg is
  // how a GL rpc method reports a rejected request.
  function call(method, args, timeout) {
    return window.$request("call", ["sid", "dnstt", method, args || {}], timeout || 10000);
  }

  function emptyForm() {
    return {
      enabled: false,
      transport: "doh",
      resolver: DEFAULT_RESOLVER.doh,
      domain: "",
      pubkey: "",
      port: "7000",
      lan: false,
      tailscale: false
    };
  }

  return {
    name: "dnsttview",

    data: function () {
      return {
        form: emptyForm(),
        saved: "", // snapshot of the settings as stored on the router
        active: false, // whether the stored settings have the client enabled
        installed: true,
        tsInstalled: false, // Tailscale is present on the router
        tsHost: "", // its control server, as found when the setting was saved
        status: { running: false, listen: "", resolver: "", tsActive: false, log: [] },
        busy: false,
        timer: null,
        gone: false
      };
    },

    computed: {
      dirty: function () {
        return this.snapshot() !== this.saved;
      }
    },

    created: function () {
      injectStyle();
      this.load();
      this.poll();
    },

    destroyed: function () {
      this.gone = true;
      clearTimeout(this.timer);
    },

    methods: {
      tr: function (key, params) {
        var path = "dnstt." + key;
        if (this.$te && this.$te(path)) return this.$t(path, params);
        var text = EN[key] || key;
        if (!params) return text;
        return text.replace(/\{(\w+)\}/g, function (match, name) {
          return name in params ? params[name] : match;
        });
      },

      snapshot: function () {
        var f = this.form;
        return JSON.stringify([
          f.enabled,
          f.transport,
          f.resolver.trim(),
          f.domain.trim(),
          f.pubkey.trim(),
          String(f.port).trim(),
          f.lan,
          f.tailscale
        ]);
      },

      load: function () {
        var t = this;
        return call("get_config").then(
          function (r) {
            if (!r || r.err_msg) return;
            t.installed = r.installed !== false;
            t.tsInstalled = !!r.ts_installed;
            t.tsHost = r.ts_host || "";
            t.active = !!r.enabled;
            t.form = {
              enabled: !!r.enabled,
              transport: TRANSPORTS.indexOf(r.transport) >= 0 ? r.transport : "doh",
              resolver: r.resolver || "",
              domain: r.domain || "",
              pubkey: r.pubkey || "",
              port: String(r.port || 7000),
              lan: !!r.lan,
              tailscale: !!r.tailscale
            };
            t.saved = t.snapshot();
          },
          function () {}
        );
      },

      poll: function () {
        var t = this;
        clearTimeout(t.timer);
        call("get_status")
          .then(
            function (r) {
              if (!r || r.err_msg) return;
              t.status = {
                running: !!r.running,
                listen: r.listen || "",
                resolver: r.resolver || "",
                tsActive: !!r.ts_active,
                log: r.log || []
              };
            },
            function () {}
          )
          .then(function () {
            if (!t.gone) t.timer = setTimeout(t.poll, POLL_MS);
          });
      },

      // A resolver the user never touched follows the transport: switching
      // away from a default (or empty) value puts the new default in place.
      setTransport: function (transport) {
        var f = this.form;
        var current = f.resolver.trim();
        if (current === "" || current === DEFAULT_RESOLVER[f.transport]) {
          f.resolver = DEFAULT_RESOLVER[transport];
        }
        f.transport = transport;
      },

      apply: function () {
        var t = this;
        var f = t.form;
        var port = String(f.port).trim();
        t.busy = true;
        call(
          "set_config",
          {
            enabled: f.enabled,
            transport: f.transport,
            resolver: f.resolver.trim(),
            domain: f.domain.trim(),
            pubkey: f.pubkey.trim(),
            port: /^\d+$/.test(port) ? Number(port) : 0,
            lan: f.lan,
            tailscale: f.tailscale
          },
          20000
        )
          .then(
            function (r) {
              if (r && r.err_msg) {
                t.$message.error(r.err_msg);
                return;
              }
              t.$message.success(t.tr("saved"));
              // give procd a moment to (re)start the client before asking
              setTimeout(t.poll, 1500);
              return t.load();
            },
            function () {}
          )
          .then(function () {
            t.busy = false;
          });
      },

      restart: function () {
        var t = this;
        t.busy = true;
        call("restart", {}, 20000)
          .then(
            function (r) {
              if (r && r.err_msg) {
                t.$message.error(r.err_msg);
                return;
              }
              t.$message.success(t.tr("restarted"));
              setTimeout(t.poll, 1500);
            },
            function () {}
          )
          .then(function () {
            t.busy = false;
          });
      }
    },

    render: function (h) {
      var t = this;
      var f = t.form;
      var s = t.status;

      function label(key, tipKey) {
        var children = [t.tr(key)];
        if (tipKey) {
          children.push(" ");
          children.push(
            h("el-tooltip", { attrs: { content: t.tr(tipKey), placement: "top", tabindex: -1 } }, [
              h("span", { staticClass: "iconfont icon-info" })
            ])
          );
        }
        return h("div", { staticClass: "dnstt-label" }, children);
      }

      // label on the left, a compact control on the right
      function row(key, tipKey, control) {
        return h("li", [label(key, tipKey), h("div", { staticClass: "dnstt-control" }, [control])]);
      }

      // label above a full-width input, for values too long for a row
      function stacked(key, tipKey, control) {
        return h("li", { staticClass: "dnstt-stack" }, [label(key, tipKey), control]);
      }

      function toggle(field) {
        return h("gl-switch", {
          attrs: { size: "small" },
          model: {
            value: f[field],
            callback: function (v) {
              f[field] = v;
            }
          }
        });
      }

      function input(field, placeholder, extra) {
        var data = extra || {};
        data.attrs = data.attrs || {};
        data.attrs.placeholder = placeholder || "";
        data.model = {
          value: f[field],
          callback: function (v) {
            f[field] = v;
          }
        };
        return h("el-input", data);
      }

      var statusClass = "";
      var statusText = t.tr("status_stopped");
      if (!t.installed) {
        statusClass = "is-warning";
        statusText = t.tr("not_installed");
      } else if (s.running) {
        statusClass = "is-success";
        statusText = t.tr("status_running", { listen: s.listen, resolver: s.resolver });
        if (s.tsActive) statusText += " " + t.tr("status_tailscale", { host: t.tsHost });
      } else if (t.active) {
        statusClass = "is-warning";
        statusText = t.tr("status_failed");
      }

      var log = s.log.length
        ? // newest first, so the latest line is visible without scrolling
          h("pre", [s.log.slice().reverse().join("\n")])
        : h("p", { staticClass: "dnstt-log-empty" }, [t.tr("log_empty")]);

      return h("div", { staticClass: "dnstt-wrapper" }, [
        h("gl-title", { attrs: { title: "DNSTT" } }),
        h("gl-card", [
          h("div", { staticClass: "main" }, [
            h("div", { staticClass: "dnstt-tips" }, [
              h("span", { staticClass: "iconfont icon-info" }),
              h("p", [t.tr("desc")])
            ]),
            h("div", { staticClass: "dnstt-status", class: statusClass }, [h("p", [statusText])]),
            h("ul", { staticClass: "dnstt-form" }, [
              row("enable", null, toggle("enabled")),
              row(
                "transport",
                null,
                h(
                  "el-select",
                  {
                    // Element UI's own default placeholder is Chinese
                    attrs: { placeholder: "" },
                    model: { value: f.transport, callback: t.setTransport }
                  },
                  TRANSPORTS.map(function (name) {
                    return h("el-option", {
                      key: name,
                      attrs: { value: name, label: t.tr("transport_" + name) }
                    });
                  })
                )
              ),
              stacked(
                "resolver",
                "resolver_tip_" + f.transport,
                input("resolver", t.tr("resolver_ph_" + f.transport))
              ),
              stacked("domain", "domain_tip", input("domain", t.tr("domain_ph"))),
              stacked(
                "pubkey",
                "pubkey_tip",
                input("pubkey", "", { staticClass: "dnstt-mono", attrs: { maxlength: 64 } })
              ),
              row("port", null, input("port", "7000", { attrs: { maxlength: 5 } })),
              row("lan", "lan_tip", toggle("lan")),
              // only offered where there is a Tailscale to send through the tunnel
              t.tsInstalled || f.tailscale ? row("tailscale", "tailscale_tip", toggle("tailscale")) : null
            ]),
            h("div", { staticClass: "dnstt-btns" }, [
              h(
                "gl-button",
                {
                  staticClass: "btn-item",
                  attrs: { type: "primary", disabled: t.busy || !t.dirty },
                  on: { click: t.apply }
                },
                [t.tr("apply")]
              ),
              t.active
                ? h(
                    "gl-button",
                    { staticClass: "btn-item", attrs: { disabled: t.busy }, on: { click: t.restart } },
                    [t.tr("restart")]
                  )
                : null
            ]),
            h("div", { staticClass: "dnstt-log" }, [
              h("div", { staticClass: "dnstt-log-title" }, [t.tr("log")]),
              log
            ])
          ])
        ])
      ]);
    }
  };
})();
