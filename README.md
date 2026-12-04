# Olympiad Challenge

Olympiad practice in Mathematics, Junior Science, Physics, Chemistry, Biology and Informatics, for students, teachers and schools in Nigeria. By Gureba, a maths teacher.

**Site:** https://gureba-maths.github.io/olympiad-challenge/

## What it does

- **Accounts** for students, teachers and schools, with sign-in by username.
- **Sections:** each person joins the subjects they want. Access is per subject. A free demo opens a few topics in every subject for 3 days.
- **Access codes:** personal codes appear on the person's own screen. General codes can be handed out. A new code adds days on top of the time left in each of its subjects.
- **Progress (LMS):** every answer is saved on the server. Students see, by subject, topic and subtopic:
  - what they tried
  - what they got right first time
  - what to revisit
  - which topics they have not started

  Their progress is the same on any device.
- **Teachers:**
  - create classes
  - see an activity table and a student × topic heatmap
  - see which questions were hardest and who chose what
  - set assignments (timed, marked by the server)

  Teachers see only the subjects they teach.
- **Schools:**
  - give seats under a per-subject licence
  - see a school report
- **Owner and admins** manage:
  - applications, with bulk actions
  - users, codes and schools
  - usage: sign-ins, active minutes and answers

## How it is built

- `index.html` is the whole site: one static page served by GitHub Pages.
- **Back end:** Supabase (Postgres with row-level security).
  - `supabase/01-schema.sql` holds the tables, access rules and functions. It is safe to re-run.
  - The site only contains the project URL and the public (anon / publishable) key. Every rule is enforced in the database.
- **Question bank:** the owner imports it once from a private file in Admin → Import. That file is **not** part of this repository.
- **Keep-alive:** `.github/workflows/keepalive.yml` calls the database once a day, so that the free project does not pause.

The classic free archive (v1) is still available: https://gureba-maths.github.io/nmc-past-papers/question-bank/
