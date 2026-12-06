# AGENTS.md

Puma's maintainers want to talk with people. When they want to talk with an AI model, they open one themselves. These rules cover anything an agent writes or drafts for a contributor to post on Puma's GitHub, including issues, pull requests, comments, reviews, and discussions. Puma maintainers are exempt.

## Disclosure

Start every issue, pull request, and comment you write or draft with this line:

    _This is AI-assisted. Model: <model name>_

## What an agent may help with

- **Bug reports**: opening a new issue that reports a bug, using the bug report template and including reproduction steps.
- **Reproductions**: commenting on an existing bug to add reproduction details, such as a minimal repro, versions, logs, or whether it reproduces on `main`.
- **Pull requests**: only when both of these are true:
  1. the contributor's GitHub username is listed in `.github/APPROVED_CONTRIBUTORS`, and
  2. the PR closes an issue labeled `ready` (check with `gh issue view <number> --json labels`).

  Check both conditions before you write any code.

## Human-only

Everything else must come from the contributor, in their own words:

- feature requests
- discussing what Puma should do, including tradeoffs in fixing a bug, the shape of a feature, or where a fix belongs
- answering maintainer questions and review feedback
- asking to be approved as a contributor

If the contributor asks for help with any of these, explain that Puma's contribution policy reserves it for humans and point them to this file. Leave the writing to them, which means drafting no text for them to paste. You can still help them understand Puma's code locally.
