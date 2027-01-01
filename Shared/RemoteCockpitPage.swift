/// The page itself: one file, nothing fetched from anywhere else.
///
/// Session titles contain process and volume names, so everything from the API
/// goes in through `textContent` and never as markup.
let remoteCockpitPage = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Keepy Uppy</title>
<style>
:root { color-scheme: light dark; --line: #8884; --soft: #8882; }
* { box-sizing: border-box; }
body { font: 17px/1.4 -apple-system, system-ui, sans-serif; margin: 0 auto; max-width: 32rem; padding: 1.25rem; }
h1 { font-size: 1.6rem; margin: 0 0 .25rem; }
p { margin: .25rem 0; }
.quiet { opacity: .65; font-size: .9rem; }
section { border: 1px solid var(--line); border-radius: 14px; margin-top: 1rem; padding: 1rem; }
button { background: var(--soft); border: 0; border-radius: 10px; color: inherit; font: inherit; min-height: 44px; padding: 0 1rem; }
button:disabled { opacity: .4; }
.row { align-items: center; display: flex; gap: .75rem; justify-content: space-between; padding: .5rem 0; }
.starts { display: grid; gap: .5rem; grid-template-columns: repeat(3, 1fr); }
#sleep { background: #c0392b; color: #fff; width: 100%; }
input { border: 1px solid var(--line); border-radius: 10px; font: inherit; margin: .5rem 0; min-height: 44px; padding: 0 .75rem; width: 100%; }
[hidden] { display: none !important; }
</style>
</head>
<body>
<h1 id="headline">Keepy Uppy</h1>
<p id="notice" class="quiet" role="status"></p>

<section id="signin" hidden>
<label for="token">Token, from Settings → CLI &amp; Advanced on your Mac</label>
<input id="token" type="password" autocomplete="off" autocapitalize="off" spellcheck="false">
<button id="use">Connect</button>
</section>

<div id="cockpit" hidden>
<section><div id="sessions"></div></section>
<section><div id="machine"></div></section>
<section>
<p>Keep this Mac awake</p>
<div class="starts">
<button data-length="1h">1 hour</button>
<button data-length="4h">4 hours</button>
<button data-length="indefinite">Indefinitely</button>
</div>
</section>
<section>
<button id="sleep">Let Mac Sleep Now</button>
<p class="quiet">Ends every session on this Mac. A trigger that still applies starts again within seconds, and once the Mac is asleep this page can't wake it.</p>
</section>
</div>

<script>
"use strict";
const $ = id => document.getElementById(id);
const KEY = "keepy-uppy-token";
let busy = false;

const given = new URLSearchParams(location.hash.slice(1)).get("token");
if (given) {
  localStorage.setItem(KEY, given);
  history.replaceState(null, "", location.pathname);
}

function signIn(text) {
  $("cockpit").hidden = true;
  $("signin").hidden = false;
  $("headline").textContent = "Keepy Uppy";
  $("notice").textContent = text;
}

async function call(path, body) {
  const options = { headers: { Authorization: "Bearer " + (localStorage.getItem(KEY) || "") } };
  if (body !== undefined) { options.method = "POST"; options.body = JSON.stringify(body); }
  const reply = await fetch(path, options);
  const value = await reply.json();
  if (reply.status === 401) { localStorage.removeItem(KEY); signIn(value.error); throw null; }
  if (!reply.ok) throw new Error(value.error);
  return value;
}

function line(parent, text, quiet) {
  const p = document.createElement("p");
  p.textContent = text;
  if (quiet) p.className = "quiet";
  parent.append(p);
}

const clock = text => new Date(text).toLocaleString([], { weekday: "short", hour: "numeric", minute: "2-digit" });

function show(status) {
  $("signin").hidden = true;
  $("cockpit").hidden = false;
  const count = status.sessions.length;
  $("headline").textContent = count ? "Staying awake" : "Free to sleep";

  const list = $("sessions");
  list.replaceChildren();
  if (!count) line(list, "No sessions are running.");
  for (const session of status.sessions) {
    const row = document.createElement("div"), words = document.createElement("div");
    row.className = "row";
    line(words, session.title);
    line(words, "Since " + clock(session.startedAt) + (session.endsAt ? ", until " + clock(session.endsAt) : ""), true);
    if (!session.canStop) line(words, "Started elsewhere, so it can't be ended on its own here.", true);
    else if (session.isTrigger) line(words, "A trigger started this, and starts it again while it still applies.", true);
    row.append(words);
    if (session.canStop) {
      const stop = document.createElement("button");
      stop.textContent = "Stop";
      stop.onclick = () => act("/api/sessions/" + session.id + "/stop");
      row.append(stop);
    }
    list.append(row);
  }

  const machine = $("machine"), t = status.telemetry;
  machine.replaceChildren();
  if (!t) { line(machine, "Battery and temperature aren't available."); return; }
  const power = { acPower: "plugged in", battery: "on battery" }[t.powerSource];
  line(machine, t.batteryPercentage == null ? "No battery reading"
    : "Battery " + t.batteryPercentage + "%" + (power ? ", " + power : ""));
  if (t.estimatedMinutesUntilBatteryCutoff != null)
    line(machine, "About " + t.estimatedMinutesUntilBatteryCutoff + " minutes until the battery guard acts", true);
  line(machine, "Temperature: " + ["normal", "warm", "hot", "critical"][t.thermalLevel]);
  line(machine, t.lidClosed ? "Lid closed" : "Lid open", true);
  if (t.pendingStopReason) line(machine, "A safety guard is about to end every session.");
  if (t.pendingResumeCount) line(machine, t.pendingResumeCount + " waiting for the battery to charge", true);
}

async function refresh() {
  if (busy || !localStorage.getItem(KEY)) return;
  try { show(await call("/api/status")); $("notice").textContent = ""; }
  catch (error) { if (error) $("notice").textContent = "Can't reach your Mac. It may be asleep."; }
}

async function act(path, body = {}) {
  if (busy) return;
  busy = true;
  document.querySelectorAll("#cockpit button").forEach(button => button.disabled = true);
  let text = "";
  try { text = (await call(path, body)).message; }
  catch (error) { text = error ? error.message : $("notice").textContent; }
  busy = false;
  document.querySelectorAll("#cockpit button").forEach(button => button.disabled = false);
  await refresh();
  $("notice").textContent = text;
}

document.querySelectorAll("[data-length]").forEach(button =>
  button.onclick = () => act("/api/sessions/start", { length: button.dataset.length }));
$("sleep").onclick = () => { if (confirm("End every session on this Mac?")) act("/api/sleep-now"); };
$("use").onclick = () => {
  const typed = $("token").value.trim();
  if (!typed) return;
  localStorage.setItem(KEY, typed);
  $("token").value = "";
  refresh();
};

if (localStorage.getItem(KEY)) refresh(); else signIn("");
setInterval(() => { if (!document.hidden) refresh(); }, 5000);
</script>
</body>
</html>
"""#
