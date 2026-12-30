# Manual

## Set up

You need a Mac with Xcode and [xcodegen](https://github.com/yonaskolb/XcodeGen), and Tailscale on both the Mac and the iPhone, signed in as the same person. To build it yourself, change the team and bundle ID in `project.yml`, and the bundle ID in `tools/install.sh`.

1. `tools/service.sh on` keeps the receiver running on the Mac, from login. `off` removes it, and `status` shows what it's doing. To run it by hand instead, use `mac/receiver.py`.
2. `tools/install.sh` installs the app and gives it the Mac's address and key. The iPhone has to be unlocked, and plugged in or on the same Wi-Fi. You only need this again to update the app.
3. Tap **Sync now** on the iPhone and turn on everything you want to copy. Keep the app open until the first sync is done.

Medications and glasses prescriptions have their own button, because Apple asks you to pick them one by one.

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

Sleep per stage for the last week:

```sql
SELECT date(start) AS day, details->>'$.label' AS stage, round(sum(julianday(end) - julianday(start)) * 24, 1) AS hours
FROM samples WHERE type = 'sleep_analysis' AND start > date('now', '-7 days') GROUP BY day, stage;
```

An iPhone and a watch both count steps, energy and distance. Adding up every row counts some of them twice, so filter by `source` or `device`.

## Who can send data

The receiver listens on the Mac's Tailscale address only. It needs the key, and it locks onto the first iPhone or iPad signed in to Tailscale as you that arrives with it. To switch phones, delete `~/Library/Application Support/VibeHealth/phone`.

The key and the database are in that folder, readable only by you, and never in this project.

## Limits

- You start each sync by hand, and the iPhone has to stay unlocked while it runs.
- The Mac has to be awake. If it isn't, sync again later: nothing is lost.
- iOS forgets deletions after a while. If you don't sync for a long time, some deleted samples may stay on the Mac.
- Medical records from hospitals and clinical documents aren't copied.

## Change it

- `tools/test.sh` checks the receiver, then syncs fake data from the simulator into a throwaway database.
- `tools/apple-types.py` reads the list of types from Apple's headers. Run it after an Xcode update to pick up new ones.
