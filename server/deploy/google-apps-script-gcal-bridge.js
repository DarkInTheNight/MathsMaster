/**
 * MathsMaster -> Google Calendar bridge (Google Apps Script web app).
 *
 * SETUP (2 minutes, no OAuth expiry, no cost):
 *  1. Go to https://script.google.com -> New project, paste this whole file.
 *  2. Project Settings (gear) -> Script properties -> add  MM_SECRET = <a long random string>.
 *     (Or, less safely, put it in the SECRET constant below.)
 *  3. Deploy -> New deployment -> type "Web app"; Execute as: Me;
 *     Who has access: Anyone. Authorise when asked. Copy the /exec URL.
 *  4. On the VPS, in /etc/mathsmaster/mathsmaster.env set
 *       MM_GCAL_WEBHOOK_URL=<the /exec URL>
 *       MM_GCAL_WEBHOOK_SECRET=<the same secret>
 *     then `systemctl restart mathsmaster`.
 *  After changing this script, use Deploy -> Manage deployments -> edit -> New version.
 *
 * The VPS POSTs { secret, calendarName, supervisions: [{id,title,start,end,location,notes}] }.
 * The list is the truth: events tagged mathsmaster_id are created / updated / deleted to match.
 *
 * v0.22 hand-ins: the VPS already expands a supervision's handInDeadline before posting it: the
 * supervision's `notes` gets a "Hand-in deadline: Tue 15 Dec 17:00" line and a linked 15-minute
 * "Hand-in: <title>" event is added with id "<id>-handin". Those are ordinary entries in the list
 * (so create / update / delete stay in sync with no script change); handInDeadline itself is also
 * passed through for reference. No need to redeploy this script for v0.22.
 */

// Fallback only; prefer the MM_SECRET script property.
const SECRET = "CHANGE_ME";
const DEFAULT_CALENDAR_NAME = "MathsMaster Supervisions";
const TAG = "mathsmaster_id";
const DAYS_BACK = 366;
const DAYS_FORWARD = 731;

function doPost(e) {
  try {
    const body = JSON.parse((e && e.postData && e.postData.contents) || "{}");
    const expected = PropertiesService.getScriptProperties().getProperty("MM_SECRET") || SECRET;
    if (!expected || expected === "CHANGE_ME" || !safeEqual(String(body.secret || ""), expected)) {
      return json({ ok: false, error: "unauthorized" });
    }
    const calendarName = String(body.calendarName || DEFAULT_CALENDAR_NAME);
    const list = Array.isArray(body.supervisions) ? body.supervisions : [];
    return json(reconcile(calendarName, list));
  } catch (err) {
    return json({ ok: false, error: String(err && err.message ? err.message : err) });
  }
}

/** Compare without early exit so timing does not leak the secret's prefix. */
function safeEqual(a, b) {
  let diff = a.length ^ b.length;
  const n = Math.max(a.length, b.length);
  for (let i = 0; i < n; i++) {
    diff |= (a.charCodeAt(i) || 0) ^ (b.charCodeAt(i) || 0);
  }
  return diff === 0;
}

function json(obj) {
  return ContentService.createTextOutput(JSON.stringify(obj)).setMimeType(ContentService.MimeType.JSON);
}

function getOrCreateCalendar(name) {
  const found = CalendarApp.getCalendarsByName(name).filter(function (c) { return c.isOwnedByMe(); });
  return found.length ? found[0] : CalendarApp.createCalendar(name);
}

function reconcile(calendarName, list) {
  const cal = getOrCreateCalendar(calendarName);
  const wanted = {};
  const times = [];
  list.forEach(function (s) {
    const start = new Date(s.start), end = new Date(s.end);
    if (!s.id || isNaN(start) || isNaN(end) || end <= start) return;
    wanted[s.id] = { id: String(s.id), title: s.title || "Supervision", start: start, end: end,
                     location: s.location || "", notes: s.notes || "" };
    times.push(start.getTime(), end.getTime());
  });

  const DAY = 86400000, now = Date.now();
  const from = new Date(Math.min.apply(null, [now - DAYS_BACK * DAY].concat(times)));
  const to = new Date(Math.max.apply(null, [now + DAYS_FORWARD * DAY].concat(times)));

  const seen = {};
  let created = 0, updated = 0, deleted = 0, unchanged = 0;

  cal.getEvents(from, to).forEach(function (ev) {
    const id = ev.getTag(TAG);
    if (!id) return; // not ours: never touch
    const w = wanted[id];
    if (!w || seen[id]) { ev.deleteEvent(); deleted++; return; } // removed, or duplicate
    seen[id] = true;
    let changed = false;
    if (ev.getTitle() !== w.title) { ev.setTitle(w.title); changed = true; }
    if (ev.getStartTime().getTime() !== w.start.getTime() || ev.getEndTime().getTime() !== w.end.getTime()) {
      ev.setTime(w.start, w.end); changed = true;
    }
    if ((ev.getLocation() || "") !== w.location) { ev.setLocation(w.location); changed = true; }
    if ((ev.getDescription() || "") !== w.notes) { ev.setDescription(w.notes); changed = true; }
    if (changed) updated++; else unchanged++;
  });

  Object.keys(wanted).forEach(function (id) {
    if (seen[id]) return;
    const w = wanted[id];
    const ev = cal.createEvent(w.title, w.start, w.end, { location: w.location, description: w.notes });
    ev.setTag(TAG, id);
    created++;
  });

  return { ok: true, created: created, updated: updated, deleted: deleted, unchanged: unchanged,
           calendarName: calendarName };
}
