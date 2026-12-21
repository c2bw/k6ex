const channelJoinDuration = new Trend("channel_join_duration", true);
const channelPushDuration = new Trend("channel_push_duration", true);

function channelText(value, text) {
  if (value === null || typeof value !== "object") return String(value).includes(text);
  return Object.values(value).some((item) => channelText(item, text));
}

function channelSession(session) {
  let index = -1;
  let pending = null;
  const waitingFor = () => (pending ? " waiting for " + pending.event : "");
  const options = {
    url: phxURL(session.socketPath, session.connect),
    headers: session.headers,
    tags: session.tags,
    timeout: session.timeout,
    waitingFor: waitingFor,
  };

  const failure = phxConnect(options, (link) => {
    let joinRef = null;
    // Messages that arrived before a step awaits them. Bounded for busy topics.
    let inbox = [];

    const next = () => {
      pending = null;
      index += 1;
      if (index >= session.events.length) return link.finish(null);
      const item = session.events[index];
      if (item.wait !== undefined) return link.wait(item.wait, next);
      if (item.awaited !== undefined) {
        pending = { event: item.awaited, item: item };
        return receive();
      }
      const started = Date.now();
      pending = { event: item.event };
      link.request(joinRef, session.topic, item.event, item.payload, (ok, response) => {
        channelPushDuration.add(Date.now() - started, Object.assign({}, session.tags, { event: item.event }));
        if (!ok) return link.finish("push " + item.event + " was rejected");
        if (item.expect !== undefined && !channelText(response, item.expect)) {
          return link.finish("the reply to " + item.event + " did not contain the expected text");
        }
        next();
      });
      // A channel may answer with a broadcast only.
      if (!item.reply) next();
    };

    const receive = () => {
      if (!pending || !pending.item) return;
      const item = pending.item;
      const found = inbox.findIndex(
        (message) => message.event === item.awaited && (item.expect === undefined || channelText(message.payload, item.expect))
      );
      if (found < 0) return;
      inbox = inbox.slice(found + 1);
      next();
    };

    link.onMessage = (topic, event, payload) => {
      if (topic !== session.topic || event === "phx_reply") return;
      if (event === "phx_error") return link.finish("the channel crashed");
      if (event === "phx_close") return link.finish("the channel closed early");
      inbox.push({ event: event, payload: payload });
      if (inbox.length > 1000) inbox.shift();
      receive();
    };

    const started = Date.now();
    pending = { event: "the join" };
    joinRef = link.request(null, session.topic, "phx_join", session.params, (ok) => {
      if (!ok) return link.finish("the join was rejected");
      channelJoinDuration.add(Date.now() - started, session.tags);
      next();
    });
  });

  phxReport("Channel", session.name, session.tags, failure);
}
