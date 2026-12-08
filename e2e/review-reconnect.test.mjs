// Client-protocol review: reconnect after a silent path loss, against the real `keyhole` binary in
// test-pattern mode (nothing is captured, no event is posted; 127.0.0.1, random port, test clock).
// Written as a reproduction that failed; it passes since the Hub hands control back within a
// session (docs/protocol.md 5.7, "Controller") and stays as the regression test.
//
//   swift build && node --test e2e/review-reconnect.test.mjs
//
// The defect, as it was. When the path dies without a close (Wi-Fi to cellular, a VPN that reconnects, a NAT
// that forgets the flow) the page notices after 20 s without a message, closes its socket locally
// and opens a new one with `hello role:"control"`. The server has not noticed yet: it keeps the old
// socket for 45 s of silence, and the old socket is still the controller ("the first client that
// asks for control gets it", Hub.hello). So the page that was controlling a moment ago comes back
// as a viewer: its clicks and keys are refused with `not_controller`. When the server finally
// drops the dead socket, control goes to nobody (Hub.detached sets controller = nil and that is
// all), so the page stays a viewer until the user presses "Take control" and confirms a dialog
// about taking control from "someone else", who was the same page.
import test from 'node:test';
import assert from 'node:assert/strict';
import { startServer, signIn, advanceClock, findBinary } from './lib/server.mjs';
import { wsConnect } from './lib/wsclient.mjs';

const skip = findBinary() ? false : 'keyhole binary not found: run "swift build" first';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

test('a page that reconnects after a silent drop controls again without "Take control"', { skip, timeout: 60000 }, async () => {
  const srv = await startServer({});
  let keepAlive;
  try {
    const { cookie } = await signIn(srv);
    const hello = { t: 'hello', v: 1, codec: 'jpeg', role: 'control', dpr: 1, vw: 800, vh: 600 };
    const link = () => wsConnect({ port: srv.port, cookie, hostHeader: srv.host, origin: srv.origin });

    // The page, controlling.
    const before = await wsConnect({ port: srv.port, cookie, hostHeader: srv.host, origin: srv.origin, autoPong: false });
    before.send(JSON.stringify(hello));
    assert.equal((await before.next((m) => m.json && m.json.t === 'hello')).json.role, 'control');

    // The path dies: nothing arrives from that socket any more, not even a pong. 25 s later the
    // page has given up on it (20 s without a message) and reconnects with the same session.
    await advanceClock(srv, 25, () => sleep(200));
    const again = await link();
    again.send(JSON.stringify(hello));
    const role = (await again.next((m) => m.json && m.json.t === 'hello')).json.role;

    // Let the server find out that the old socket is dead (45 s of silence), while the new one
    // keeps talking as the page does.
    keepAlive = setInterval(() => again.send(JSON.stringify({ t: 'ping', c: 1 })), 200);
    await advanceClock(srv, 40, () => sleep(300));
    await sleep(500);
    clearInterval(keepAlive);
    assert.ok(before.messages.some((m) => m.close), 'the server has dropped the dead socket by now');

    const states = again.messages.filter((m) => m.json && m.json.t === 'state').map((m) => m.json.controller);
    const controls = states.length ? states[states.length - 1] === true : role === 'control';
    assert.equal(controls, true,
      `the only live connection asked for control and is a viewer: hello.role=${role}, state.controller=${JSON.stringify(states)}`);
    assert.equal(role, 'control', 'and it should not have had to wait for the dead socket to time out');
    before.destroy();
    again.destroy();
  } finally {
    clearInterval(keepAlive);
    await srv.stop();
  }
});
