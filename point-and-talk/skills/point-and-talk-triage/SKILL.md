---
name: point-and-talk-triage
description: "Triage the latest Point and Talk recording of the current project with the owner on a visual Triage Board with a picture of every proposed fix, file the approved batch as queue tasks with screenshots, and discuss in chat only the findings the owner marked Discuss."
disable-model-invocation: true
---

Read `PROCEDURE.md` in this skill's folder completely and follow it. It finds the session, the project and the project's optional adapter instructions by itself, and it reuses the `point-and-talk-review` skill for the review. You write the findings as `findings.json` in the session folder and `afkmode talk triage-page` renders the board from it; never write the page yourself.
