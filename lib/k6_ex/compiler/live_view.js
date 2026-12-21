const liveJoinDuration = new Trend("liveview_join_duration", true);
const liveEventDuration = new Trend("liveview_event_duration", true);

// Keeps the rendered page up to date from LiveView diffs. The merge rules follow
// rendered.js in Phoenix LiveView (MIT License, Copyright (c) 2018 Chris McCord).
// Keys: s statics, c components, p shared statics, k keyed entries, kc their
// count, d entries before LiveView 1.1.
class LiveTree {
  constructor(rendered) {
    this.root = {};
    this.components = {};
    this.merge(rendered);
  }

  static isObject(value) {
    return value !== null && typeof value === "object" && !Array.isArray(value);
  }

  static clone(value) {
    return JSON.parse(JSON.stringify(value));
  }

  merge(source) {
    const diff = Object.assign({}, source);
    const changed = diff.c;
    ["c", "r", "e", "t"].forEach((key) => delete diff[key]);
    this.root = diff.s !== undefined ? this.resolve(diff, null) : this.mergeInto(this.root, this.resolve(diff, null));
    if (!changed) return;

    const merged = {};
    const component = (id) => {
      if (merged[id]) return merged[id];
      const part = Object.assign({}, changed[id]);
      if (typeof part.s === "number") {
        // Statics shared with another component, new (positive) or known (negative).
        const base = LiveTree.clone(part.s > 0 ? component(part.s) : this.components[-part.s]);
        delete part.s;
        merged[id] = this.mergeInto(base, this.resolve(part, null));
      } else if (part.s !== undefined || !this.components[id]) {
        merged[id] = this.resolve(part, null);
      } else {
        merged[id] = this.mergeInto(LiveTree.clone(this.components[id]), this.resolve(part, null));
      }
      return merged[id];
    };
    Object.keys(changed).forEach(component);
    Object.assign(this.components, merged);
  }

  // Replaces references to shared statics, which are only valid within one diff.
  resolve(node, templates) {
    if (Array.isArray(node)) return node.map((item) => this.resolve(item, templates));
    if (!LiveTree.isObject(node)) return node;
    const shared = node.p || templates;
    const result = {};
    Object.keys(node).forEach((key) => {
      if (key === "p" || key === "stream") return;
      if (key === "s") result.s = typeof node.s === "number" && shared ? shared[node.s] : node.s;
      else result[key] = this.resolve(node[key], shared);
    });
    return result;
  }

  mergeInto(target, source) {
    if (source.k !== undefined) return this.mergeKeyed(target, source);
    Object.keys(source).forEach((key) => {
      const value = source[key];
      if (LiveTree.isObject(value) && value.s === undefined && LiveTree.isObject(target[key])) {
        target[key] = this.mergeInto(target[key], value);
      } else {
        target[key] = value;
      }
    });
    return target;
  }

  mergeKeyed(target, source) {
    const before = (target.k && LiveTree.clone(target.k)) || {};
    const entries = target.k || {};
    Object.keys(source.k).forEach((key) => {
      const entry = source.k[key];
      if (key === "kc" || key === "km") return;
      if (Array.isArray(entry)) entries[key] = this.mergeInto(LiveTree.clone(before[entry[0]]), entry[1]);
      else if (typeof entry === "number") entries[key] = before[entry];
      else entries[key] = this.mergeInto(entries[key] || {}, entry);
    });
    for (let i = source.k.kc; i < (entries.kc || 0); i++) delete entries[i];
    entries.kc = source.k.kc;
    target.k = entries;
    if (source.s !== undefined) target.s = source.s;
    return target;
  }

  html() {
    return this.render(this.root);
  }

  render(node) {
    if (typeof node === "number") return this.renderComponent(node);
    if (!LiveTree.isObject(node)) return node === undefined || node === null ? "" : String(node);
    if (node.k) {
      let text = "";
      for (let i = 0; i < node.k.kc; i++) text += this.interleave(node.s, node.k[i]);
      return text;
    }
    if (node.d) return node.d.map((entry) => this.interleave(node.s, entry)).join("");
    return this.interleave(node.s, node);
  }

  interleave(statics, dynamics) {
    if (!statics) return "";
    let text = statics[0];
    for (let i = 1; i < statics.length; i++) text += this.render(dynamics[i - 1]) + statics[i];
    return text;
  }

  renderComponent(id) {
    const component = this.components[id];
    if (!component) return "";
    const mark = ' data-phx-component="' + id + '"';
    return this.render(component).replace(/^((?:\s|<!--[\s\S]*?-->)*<[^\s/>]+)/, (tag) => tag + mark);
  }
}

function livePath(url) {
  const path = urlPath(url);
  try {
    return decodeURI(path);
  } catch (_error) {
    return path;
  }
}

function liveContains(html, text) {
  if (html.includes(text)) return true;
  const escaped = text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&#39;");
  return html.includes(escaped);
}

function liveBytes(content) {
  if (typeof content === "number") return new Uint8Array(content).fill(120);
  const text = unescape(encodeURIComponent(content));
  return Uint8Array.from({ length: text.length }, (_, i) => text.charCodeAt(i));
}

function livePage(url, session) {
  const page = http.get(url, { headers: session.headers, tags: session.tags });
  const path = livePath(page.url);
  if (page.status !== 200) return { failure: "the page returned status " + page.status };
  if (path !== livePath(url)) return { failure: "the page redirected to " + path };
  const html = page.html();
  const main = html.find("[data-phx-main]").first();
  if (main.size() === 0) return { url: page.url, body: page.body || "", live: false };
  return {
    url: page.url,
    live: true,
    topic: "lv:" + main.attr("id"),
    session: main.attr("data-phx-session"),
    static: main.attr("data-phx-static"),
    csrf: html.find("meta[name='csrf-token']").first().attr("content") || "",
  };
}

function liveSession(session) {
  const origin = baseURL.replace(/^([a-z]+:\/\/[^/]+).*$/i, "$1");
  // Survives a full page load in the middle of the session.
  const state = { index: -1, pending: null, uploads: 0 };
  let failure = null;
  let target = session.url;

  while (target !== null && failure === null) {
    const page = livePage(target, session);
    target = null;
    if (page.failure) {
      failure = page.failure;
    } else if (!page.live) {
      const item = state.pending && state.pending.item;
      if (item === null || state.index < session.events.length - 1) {
        failure = livePath(page.url) + " is not a LiveView";
      } else if (item.expect !== undefined && !liveContains(page.body, item.expect)) {
        failure = livePath(page.url) + " did not contain the expected text";
      }
    } else {
      failure = liveConnect(session, state, page, origin, (url) => (target = url));
    }
  }
  phxReport("LiveView", session.name, session.tags, failure);
}

function liveConnect(session, state, page, origin, load) {
  const describe = () => (state.pending ? " waiting for event " + state.pending.name : "");
  const options = {
    url: phxURL(session.socketPath, { _csrf_token: page.csrf, _mounts: 0, _mount_attempts: 0 }),
    headers: session.headers,
    tags: session.tags,
    timeout: session.timeout,
    waitingFor: describe,
  };

  return phxConnect(options, (link) => {
    let joinRef = null;
    let tree = null;
    let url = page.url;

    const settle = () => {
      const pending = state.pending;
      if (pending === null || !pending.replied || pending.navigating) return;
      const item = pending.item;
      if (typeof item.navigate === "string" && livePath(url) !== livePath(origin + item.navigate)) return;
      if (item.navigate === true && !pending.moved) return;
      if (item.expect !== undefined && !liveContains(tree.html(), item.expect)) return;
      next();
    };

    const reload = (to) => {
      load(to);
      link.finish(null);
    };

    const join = (address, onError) => {
      const started = Date.now();
      const payload = Object.assign(address, {
        params: { _csrf_token: page.csrf, _mounts: 0, _mount_attempts: 0 },
        session: page.session,
        static: page.static,
        sticky: false,
      });
      joinRef = link.request(null, page.topic, "phx_join", payload, (ok, response) => {
        if (!ok) return onError(response);
        liveJoinDuration.add(Date.now() - started, session.tags);
        tree = new LiveTree(response.rendered);
        if (state.pending === null) return next();
        state.pending.navigating = false;
        settle();
      });
    };

    const navigate = (kind, to) => {
      const pending = state.pending;
      const path = livePath(origin + to);
      if (!/^\/(?!\/)/.test(to)) return link.finish("redirected to another site");
      if (pending === null || pending.item.navigate === undefined) return link.finish("redirected to " + path);
      if (typeof pending.item.navigate === "string" && path !== livePath(origin + pending.item.navigate)) {
        return link.finish("redirected to " + path + " instead of " + pending.item.navigate);
      }
      pending.replied = true;
      pending.moved = true;
      pending.navigating = true;
      url = origin + to;
      if (kind === "redirect") return reload(url);
      // Within a live session the socket stays open. The server refuses other
      // pages, and a browser then loads them.
      join({ redirect: url }, () => reload(url));
    };

    const response = (ok, body, started) => {
      const pending = state.pending;
      liveEventDuration.add(Date.now() - started, Object.assign({}, session.tags, { event: pending.name }));
      if (body.redirect) return navigate("redirect", body.redirect.to);
      if (body.live_redirect) return navigate("live_redirect", body.live_redirect.to);
      if (!ok) return link.finish("event " + pending.name + " was rejected");
      if (body.diff) tree.merge(body.diff);
      pending.replied = true;
      settle();
    };

    const element = (selector) => {
      const found = parseHTML(tree.html()).find(selector).first();
      if (found.size() > 0) return found;
      link.finish("no element matches " + selector);
      return null;
    };

    // The component that handles events of `found`, or undefined for the LiveView.
    const componentOf = (found) => {
      const id = found.closest("[data-phx-component]").attr("data-phx-component");
      return id === undefined ? undefined : Number(id);
    };

    const targetOf = (value) => {
      if (value === undefined || value === null || value === "") return undefined;
      if (/^[0-9]+$/.test(String(value))) return Number(value);
      const found = element(String(value));
      return found === null ? undefined : componentOf(found);
    };

    const push = (payload) => {
      const started = Date.now();
      link.request(joinRef, page.topic, "event", payload, (ok, body) => response(ok, body, started));
    };

    const press = (item) => {
      const found = element(item.press);
      if (found === null) return;
      const href = found.attr("href");
      let action = found.attr("phx-click");
      const linkKind = found.attr("data-phx-link");
      const visit = (kind, to) => {
        if (item.navigate === undefined) item.navigate = true;
        if (kind !== "patch") return navigate("live_redirect", to);
        const started = Date.now();
        state.pending.moved = true;
        url = origin + to;
        link.request(joinRef, page.topic, "live_patch", { url: url }, (ok, body) => response(ok, body, started));
      };
      if (linkKind) return visit(linkKind, href);
      if (!action) return link.finish(item.press + " has no phx-click");

      const values = {};
      const attributes = found.get(0).attributes();
      Object.keys(attributes).forEach((name) => {
        if (name.startsWith("phx-value-")) values[name.slice(10)] = attributes[name].value;
      });
      let where = found.attr("phx-target");
      if (action.startsWith("[")) {
        const command = JSON.parse(action).find(([kind]) => ["push", "navigate", "patch"].includes(kind));
        if (!command) return link.finish(item.press + " does not send an event");
        if (command[0] !== "push") return visit(command[0], command[1].href);
        action = command[1].event;
        if (command[1].target !== undefined) where = command[1].target;
        Object.assign(values, command[1].value || {});
      }
      state.pending.name = action;
      push({ type: "click", event: action, value: values, cid: targetOf(where) });
    };

    const upload = (item) => {
      const input = element(item.upload);
      if (input === null) return;
      const uploadRef = input.attr("data-phx-upload-ref");
      if (!uploadRef) return link.finish(item.upload + " is not a LiveView upload");
      const form = input.closest("form");
      const cid = targetOf(form.attr("phx-target"));
      const bytes = liveBytes(item.content);
      const entry = {
        ref: String(state.uploads++),
        name: item.filename,
        relative_path: "",
        type: item.contentType,
        size: bytes.length,
        last_modified: 0,
        path: input.attr("name"),
      };
      const started = Date.now();
      const send = (event, payload, done) =>
        link.request(joinRef, page.topic, event, payload, (ok, body) => {
          if (body.diff) tree.merge(body.diff);
          if (!ok || body.redirect || body.live_redirect) return link.finish("the upload was rejected");
          done(body);
        });
      const transfer = (body) => {
        const token = body.entries && body.entries[entry.ref];
        if (!token) return link.finish("the upload was rejected: " + JSON.stringify(body.error || body.errors || ""));
        if (typeof token !== "string") return link.finish("external uploads are not supported");
        const topic = "lvu:" + entry.ref;
        const size = body.config.chunk_size;
        let offset = 0;
        const uploadJoin = link.request(null, topic, "phx_join", { token: token }, (ok) => {
          if (!ok) return link.finish("the upload channel was rejected");
          chunk();
        });
        const chunk = () => {
          const part = bytes.slice(offset, offset + size);
          link.requestBinary(uploadJoin, topic, "chunk", part, (ok) => {
            if (!ok) return link.finish("the upload failed");
            offset += part.length;
            const progress = Math.floor((offset / bytes.length) * 100);
            const report = { event: null, ref: uploadRef, entry_ref: entry.ref, progress: progress, cid: cid };
            send("progress", report, () => {
              if (offset < bytes.length) return chunk();
              response(true, {}, started);
            });
          });
        };
      };
      const preflight = () => send("allow_upload", { ref: uploadRef, entries: [entry], cid: cid }, transfer);
      const change = form.attr("phx-change");
      if (!change) return preflight();
      const value = "_target=" + encodeURIComponent(input.attr("name"));
      send("event", { type: "form", event: change, value: value, uploads: { [uploadRef]: [entry] }, cid: cid }, preflight);
    };

    const next = () => {
      state.pending = null;
      state.index += 1;
      if (state.index >= session.events.length) return link.finish(null);
      const item = session.events[state.index];
      if (item.wait !== undefined) return link.wait(item.wait, next);
      state.pending = { item: item, name: item.event || item.press || "upload", replied: false };
      if (item.press !== undefined) return press(item);
      if (item.upload !== undefined) return upload(item);
      let cid;
      if (item.target !== undefined) {
        const found = element(item.target);
        if (found === null) return;
        cid = componentOf(found);
        if (cid === undefined) return link.finish(item.target + " is not inside a component");
      }
      push({ type: item.type, event: item.event, value: item.value, cid: cid });
    };

    link.onMessage = (topic, event, payload, from) => {
      // Messages of a page that was left have another join reference.
      if (topic !== page.topic || (from !== null && from !== joinRef)) return;
      if (event === "phx_error") return link.finish("the LiveView crashed" + describe());
      if (event === "phx_close") return link.finish("the LiveView closed early");
      if (event === "redirect" || event === "live_redirect") return navigate(event, payload.to);
      if (tree === null) return;
      if (event === "diff") tree.merge(payload);
      if (event === "live_patch") {
        url = origin + payload.to;
        if (state.pending) state.pending.moved = true;
      }
      settle();
    };

    join({ url: page.url }, (body) => {
      const to = body.redirect || body.live_redirect;
      if (!to) return link.finish("the join was rejected");
      const path = livePath(origin + to.to);
      link.finish("the page redirected to " + path + " while joining");
    });
  });
}
