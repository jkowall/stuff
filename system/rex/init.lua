-- Resume Codex after a reboot or server restart. Codex doesn't report its session
-- to Rex, so ~/.local/bin/codex-{work,personal} report "codex resume --last"
-- themselves (see ~/.local/lib/rex-codex-resume.sh). This rule trusts exactly
-- that command and keeps CODEX_HOME, so personal panes come back as personal.
-- https://www.superlogical.com/rex/docs/customize/resume-rules.md
rex.set("resume.trust.codex-last", {
  command = { "codex", "resume", "--last" },
  env = { CODEX_HOME = "keep" },
})
