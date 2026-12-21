let phxFailureLogged = false;

function phxURL(path, params) {
  const query = Object.keys(params).map((key) => encodeURIComponent(key) + "=" + encodeURIComponent(String(params[key])));
  return baseURL.replace(/^http/i, "ws") + path + "/websocket?" + query.concat("vsn=2.0.0").join("&");
}

// Opens a Phoenix socket and blocks until `finish` is called. Returns the reason
// for a failure, or null.
function phxConnect(options, start) {
  let failure = null;
  let finished = false;
  const cookies = http.cookieJar().cookiesForURL(baseURL + "/");
  const cookie = Object.keys(cookies).map((name) => name + "=" + cookies[name][0]).join("; ");
  const headers = Object.assign({}, options.headers, cookie ? { Cookie: cookie } : {});

  try {
    const response = ws.connect(options.url, { headers: headers, tags: options.tags }, (socket) => {
      // k6 hangs when a socket callback throws, so report the error instead.
      const guard = (callback) => (value) => {
        try {
          return callback(value);
        } catch (error) {
          link.finish("script error: " + error);
        }
      };
      let ref = 0;
      const waiting = {};
      const link = {
        onMessage: () => {},
        finish: (reason) => {
          if (finished) return;
          failure = reason || null;
          finished = true;
          socket.close();
        },
        wait: (seconds, done) => {
          if (seconds > 0) socket.setTimeout(guard(() => finished || done()), seconds * 1000);
          else done();
        },
        // Sends a message and calls done(ok, response) with the reply. A join
        // uses its own reference for the channel.
        request: (joinRef, topic, event, payload, done) => {
          const id = String(++ref);
          if (done) waiting[id] = done;
          socket.send(JSON.stringify([event === "phx_join" ? id : joinRef, id, topic, event, payload]));
          return id;
        },
        requestBinary: (joinRef, topic, event, bytes, done) => {
          const id = String(++ref);
          waiting[id] = done;
          const parts = [joinRef, id, topic, event];
          const header = [0].concat(parts.map((part) => part.length));
          parts.forEach((part) => {
            for (let i = 0; i < part.length; i++) header.push(part.charCodeAt(i));
          });
          const message = new Uint8Array(header.length + bytes.length);
          message.set(header, 0);
          message.set(bytes, header.length);
          socket.sendBinary(message.buffer);
        },
      };

      socket.on("open", guard(() => start(link)));
      socket.on("message", guard((data) => {
        if (finished) return;
        const [joinRef, id, topic, event, payload] = JSON.parse(data);
        if (event === "phx_reply" && waiting[id]) {
          const done = waiting[id];
          delete waiting[id];
          done(payload.status === "ok", payload.response || {});
        } else {
          link.onMessage(topic, event, payload, joinRef);
        }
      }));
      socket.on("error", (error) => link.finish("WebSocket error " + error.error()));
      socket.on("close", () => link.finish("the WebSocket closed early"));
      socket.setInterval(() => link.request(null, "phoenix", "heartbeat", {}), 30000);
      socket.setTimeout(() => link.finish("timed out" + options.waitingFor()), options.timeout);
    });
    if (response.status !== 101) return "WebSocket upgrade returned status " + response.status;
    return finished ? failure : "the WebSocket closed early";
  } catch (error) {
    return "WebSocket connection failed: " + error;
  }
}

function phxReport(kind, name, tags, failure) {
  if (failure !== null && !phxFailureLogged) {
    phxFailureLogged = true;
    console.warn(kind + " " + name + ": " + failure);
  }
  check(null, { [kind.toLowerCase().replace("liveview", "live") + " " + name]: () => failure === null }, tags);
}
