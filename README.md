<p align="center"><img src="docs/logo.png" width="140" alt="Vibe Health"></p>

# Vibe Health

An iPhone app that copies Apple Health and Garmin Connect to your own Mac.

Apple Health has no API, and Garmin keeps its own for companies, so your scripts, your databases and your AI can't read them. Tap Sync now once, and it all lands in one SQLite file they can.

![On the iPhone](docs/iphone.png)

**It takes nearly everything.** Workouts with their routes, heart rate, sleep, weight, ECGs, moods, symptoms, food: about 200 kinds of data, with the full history.

**Garmin too, if you like.** Sign in on Garmin's own page, inside the app. You get what Garmin doesn't pass on to Apple Health: HRV, training readiness, recovery time, Body Battery, and every activity with its track. It's unofficial, so it can break when Garmin changes its site.

**Then it keeps up by itself.** It syncs when you open it, and in the background when iOS allows. It sends only what you've added or deleted since. If it's cut off, it picks up where it was.

**Your AI can ask.** An MCP server on your Mac lets Claude and others read it: "how did I sleep this month?" It can't change anything, and it only runs while your AI is using it.

**It works away from home.** Your iPhone reaches your Mac over Tailscale, from any network.

**It stays yours.** Vibe Health has no server and no account. Your Mac listens on your private network only, and accepts one phone: yours. Only what you ask an AI goes further: what it reads is sent to whoever runs it.

---

Made for my own questions about my own data. Its siblings are [Vibe Run](https://github.com/bstnfrmry/vibe-run), for running outside, [Vibe Ride](https://github.com/bstnfrmry/vibe-ride), for the home trainer, and [Vibe Lift](https://github.com/bstnfrmry/vibe-lift), for the gym. How to set it up and query it is in [the manual](docs/manual.md). The map of Garmin's addresses comes from [python-garminconnect](https://github.com/cyberjunky/python-garminconnect).
