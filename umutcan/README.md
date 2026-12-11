# UMUTCAN self-study LMS (pilot)

A self-study platform that runs beside Olympiad Challenge, at `/umutcan/` on the same site. It uses the same accounts and classes.

- **Students:** exams on a digital answer sheet (marked by the server), video/reading/practice assignments, a study log, progress by topic with missing topics, and mentor notes.
- **Mentors (Olympiad Challenge teachers):** classes with join codes, assignments, a student list with warning signs, suggestions to students, and question analysis.
- **Tracking:** books (PDF) and YouTube videos opened in the Library record time per page and minutes and progress per video. A student's sign-ins and active minutes on Olympiad Challenge appear on their page too.

## Set-up (once)

1. In Supabase: Dashboard → SQL Editor → New query → paste `supabase/02-umutcan.sql` → Run.
   It creates its own schema (`lms`), its functions (`public.lms_*`) and a private storage bucket (`lms-books`). It does not change Olympiad Challenge tables or rules, and it is safe to re-run.
2. Open `https://gureba-maths.github.io/olympiad-challenge/umutcan/`.

## Files

- `index.html`: the whole page. The brand name is set at the top of its script; the logo is the `#logo` symbol.
- `lib/supabase.js` (supabase-js 2.45.4, MIT), `lib/pdf.min.js` and `lib/pdf.worker.min.js` (PDF.js 3.11.174, Apache-2.0).
