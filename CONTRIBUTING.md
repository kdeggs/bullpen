# Contributing to Bullpen

Thanks for helping. Bug reports, ideas and pull requests are all welcome.

## Before you write code

- **Bug:** open a bug report with the steps, what you expected and what happened.
- **Feature:** open a feature request first, so we can agree on the shape before you spend time on it.
- **Small fix:** go straight to a pull request.

## Set up

You need an Apple silicon Mac with macOS 26 or newer, and Xcode 27. Then run `make check`. It should pass on a fresh clone.

[AGENTS.md](AGENTS.md) holds the layout, the rules for the code, and how we name and sort issues. They apply to people and AI agents alike.

## Pull requests

1. Branch from `main` and keep to one topic.
2. Add a test that fails without your change.
3. Run `make check`. GitHub checks pull requests only for secrets and home folder paths. A maintainer runs `make check` there before a release.
4. Add a line under "Unreleased" in [CHANGELOG.md](CHANGELOG.md) if a user would notice the change.
5. Fill in the pull request template, including how you tested it.

Using an AI agent is fine. You are responsible for what you submit, so read it and run it first.

## Private names

Never include client, film or project names, file paths from your home folder, or frames from real work. List your own private words in a file called `.private-names`, one per line, and `make names` will catch them. Git ignores that file.

By contributing, you agree that your work is released under the [MIT license](LICENSE).
