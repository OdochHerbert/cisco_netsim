# CCNP NetSim
 
A browser-based, IOS-style CLI trainer for Cisco routing study (ENARSI), built with Python and Flask. Configure simulated routers, check the results with `show` commands and get your lab graded. No real hardware or IOS images needed.
 
## Features
- 6 built-in labs (OSPF, EIGRP, eBGP) with automatic grading
- Randomised OSPF lab generator
- Chapter notes and quizzes
- Import your own chapters (Markdown, PDF), question banks and labs (Markdown)
- Everything you add is stored in one SQLite file, `library.db`
 
## Requirements
Python 3.10 or newer on Linux or macOS.
 
## Quick start
```bash
git clone https://github.com/<your-username>/ccnp-netsim.git
cd ccnp-netsim
./run.sh
```
Open the URL it prints (default `http://127.0.0.1:5000`).
 
On Windows:
```powershell
python -m venv .venv
.venv\Scripts\activate
pip install -r requirements.txt
python app.py
```
 
## Commands
| Command | What it does |
|---|---|
| `./run.sh` | Set up and start |
| `./run.sh --port 8080` | Use another port |
| `./run.sh --check` | Set up and verify without serving |
| `./run.sh --reset-db` | Back up and empty the database, then start |
| `./run.sh --stop` | Stop the server |
 
`--test` and `--docs` need `tests/` and `make_docs.py`, which are not in this repository yet.
 
## Writing a lab
See [`examples/my-lab-example.md`](examples/my-lab-example.md).
 
## Project layout
```
app.py            Flask routes
engine/           CLI parser, protocol simulation, labs, quizzes, importers
templates/        Web interface
examples/         Sample lab in Markdown
run.sh            Setup and start script
```
 
## Security
This is a local study tool with no login. It listens on `0.0.0.0`, so others on your network can reach it. To restrict it to your computer, change `host` at the bottom of `app.py` to `127.0.0.1`. Never set `DEBUG` on a shared network: the Flask debugger allows code execution.
 
## Disclaimer
This is an independent study project, not affiliated with or endorsed by Cisco. It simulates a subset of IOS behaviour, so confirm anything important on real equipment or official documentation.
 
