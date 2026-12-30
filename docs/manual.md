# Manual

## Set up

You need a Mac with Xcode and [xcodegen](https://github.com/yonaskolb/XcodeGen), and Tailscale on both the Mac and the iPhone, signed in as the same person. To build it yourself, change the team and bundle ID in `project.yml`, and the bundle ID in `tools/install.sh`.

1. `tools/service.sh on` keeps the receiver running on the Mac, from login. `off` removes it, and `status` shows what it's doing. To run it by hand instead, use `mac/receiver.py`.
2. `tools/install.sh` installs the app and gives it the Mac's address and key. The iPhone has to be unlocked, and plugged in or on the same Wi-Fi. You only need this again to update the app.
3. Tap **Sync now** on the iPhone and turn on everything you want to copy. Keep the app open until the first sync is done.

## Garmin Connect

In the app, open Settings (the gear), then **Connect Garmin**, and sign in with your email and password. Garmin's page closes by itself, and the sync starts.

It copies activities with their tracks, daily summaries, sleep, HRV, training readiness with recovery time, Body Battery, training status, VO2 max, race predictions, weight, blood pressure, nutrition, personal records and more. Then come the details of each day, such as heart rate and stress minute by minute: up to 500 requests per sync, newest first, so a long history takes several syncs.

- It goes back to a year before your first activity.
- It syncs only while the app is open, not in the background.
- Unlike the rest, it has only been tried on an account without watch data. Sleep, HRV and the other daily measurements are tested with made-up answers.
- It isn't official. If something is missing, `garmin_sources` says what each source answered.
- **Disconnect Garmin** ends the session on the iPhone. What's on the Mac stays.

## Query

The database is `~/Library/Application Support/VibeHealth/health.db`.

```sh
sqlite3 ~/Library/Application\ Support/VibeHealth/health.db \
  "SELECT type, count(*), min(start), max(start) FROM samples GROUP BY type"
```

It has one table, `samples`:

| column | |
|---|---|
| `uuid` | Apple Health's own ID |
| `type` | `step_count`, `heart_rate`, `body_mass`… Apple's names, in lower case with underscores |
| `start`, `end` | UTC |
| `value`, `unit` | percentages go from 0 to 100 |
| `source`, `device` | the app and the device it came from |
| `details` | JSON: everything else, including Apple's own metadata |
| `received_at` | UTC |

Some types put more in `details`:

| type | value | details |
|---|---|---|
| `workout` | minutes | `activity`, `events`, and totals or averages such as `$.distance_walking_running.total` |
| `workout_route` | number of points | `points`, in the order given by `columns` |
| `sleep_analysis` and other events | Apple's code | `label`, such as "asleep deep" or "mild" |
| `heart_rate` and other measurements | the reading, or the average of several | `min`, `max` and `readings` (seconds from `start`, value) when Apple packed several into one |
| `electrocardiogram` | average heart rate | `result`, `microvolts` |
| `heartbeat_series` | number of beats | `beats` |
| `state_of_mind` | -1 to 1 | `kind`, `feelings`, `about` |
| `activity_rings` | active kcal | one row per day, with goals |
| `profile` | | date of birth, sex, blood type |

Garmin's types start with `garmin_`, and `details` holds Garmin's own answer, without your name and ids:

| type | value |
|---|---|
| `garmin_activity` | minutes. `garmin_activity_detail` has the track and the samples |
| `garmin_day` | steps. `details` has the whole daily summary |
| `garmin_sleep`, `garmin_body_battery`, `garmin_training_status`… | in `details` |
| `garmin_hrv` | average of the night, in ms |
| `garmin_training_readiness` | score. `details->>'$.recoveryTime'` is in minutes |
| `garmin_sleep_detail`, `garmin_heart_rate_detail`, `garmin_stress_detail`… | one row per day, with every reading |

If Garmin also writes to Apple Health, the same workout is there twice: as `workout` and as `garmin_activity`.

Sleep per stage for the last week:

```sql
SELECT date(start) AS day, details->>'$.label' AS stage, round(sum(julianday(end) - julianday(start)) * 24, 1) AS hours
FROM samples WHERE type = 'sleep_analysis' AND start > date('now', '-7 days') GROUP BY day, stage;
```

An iPhone and a watch both count steps, energy and distance. Adding up every row counts some of them twice, so filter by `source` or `device`.

## Ask an AI

`mac/mcp_server.py` is an MCP server: it lets an AI app on this Mac read the database. For Claude Code, from this folder:

```sh
claude mcp add --scope user vibe-health -- /usr/bin/python3 "$PWD/mac/mcp_server.py"
```

For other apps, give them the command `/usr/bin/python3` with the full path of `mac/mcp_server.py` as its argument. The app starts it when needed.

| tool | |
|---|---|
| `types` | what's stored, with dates and sources |
| `trend` | one measurement per day, month or year |
| `sleep` | hours and stages per night |
| `query` | any SQL that only reads |

`trend` and `sleep` don't count twice what several devices recorded: `trend` keeps the highest source of each hour, and `sleep` picks one source per night. So a total can differ a little from the Health app.

It has no port, and can't write or open other files. But what the AI reads goes to whoever runs that AI, such as Anthropic for Claude.

## Who can send data

The receiver listens on the Mac's Tailscale address only. It needs the key, and it locks onto the first iPhone or iPad signed in to Tailscale as you that arrives with it. To switch phones, delete `~/Library/Application Support/VibeHealth/phone`.

The key and the database are in that folder, readable only by you, and never in this project.

## Limits

- After the first time, it syncs when you open the app, and in the background about once an hour at most. iOS decides when, only while the iPhone is unlocked, and not if you've swiped the app away.
- Keep the app open for the first sync, or any long one. If it's cut off, it continues when you open the app again.
- The Mac has to be awake. If it isn't, sync again later: nothing is lost.
- iOS forgets deletions after a while. If you don't sync for a long time, some deleted samples may stay on the Mac.
- Medical records from hospitals, clinical documents, medications and glasses prescriptions aren't copied.

## Change it

- `tools/test.sh` checks the receiver and the MCP server, then syncs fake data, and a pretend Garmin, from the simulator into a throwaway database.
- `tools/apple-types.py` reads the list of types from Apple's headers. Run it after an Xcode update to pick up new ones.
