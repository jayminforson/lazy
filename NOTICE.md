# NOTICE

This project bundles agent skill documentation under the MIT license:

- **hermes-agent skills** (the 25 root skills and the
  `skills-integration` / `skills-bundled` sets: airtable, apple-notes,
  apple-reminders, blender-toolkit, claude-code, claude-design, codex,
  excalidraw, findmy, github-auth, github-code-review, github-issues,
  github-pr-workflow, github-repo-management, google-workspace, imessage,
  linear, maps, notion, obsidian, ocr-and-documents, polymarket,
  powerpoint, spotify, youtube-content, clickup, dropbox, gmail,
  googledocs, googletasks, hubspot, jira, microsoft_teams, outlook,
  salesforce, cua-driver, vercel-deploy) are vendored unmodified from
  [NousResearch/hermes-agent](https://github.com/nousresearch/hermes-agent),
  © Nous Research 2025, licensed under the MIT License.
  https://github.com/nousresearch/hermes-agent/blob/main/LICENSE

- **blender-toolkit** (`blender-toolkit`, formerly `blender.md`) is vendored
  from [dev-gom/claude-code-marketplace](https://github.com/dev-gom/claude-code-marketplace)
  plugin `blender-toolkit/skills/SKILL.md`, MIT-licensed.

The skill texts are embedded in the app source
(`Clicky/BundledSkills+Hermes.swift`, `Clicky/BundledSkills+Work.swift`)
and written to `Application Support/com.yourcompany.leanring-buddy/skills/`
for local browsing. The same attribution line appears in-app on
Home → Skills.

---

## Skills installed from GitHub (M12)

Skills the user installs at runtime from a public GitHub repository are
**not** vendored by this project. Each one keeps the `license` field from
its own `SKILL.md` frontmatter, shown as a chip next to the skill name on
Home → Skills and written into the mirrored file at
`Application Support/com.yourcompany.leanring-buddy/skills/imported/`.

The app follows the [Agent Skills specification](https://agentskills.io/specification)
(`SKILL.md` with YAML frontmatter), the same open standard OpenJarvis
adopts, so any conforming repository can be installed with
`owner/repo`. Installation is keyless — it uses only the public GitHub API
and `raw.githubusercontent.com` — and importing a skill never changes its
license or claims ownership of it.

---

## Sticky board handwriting font

`Clicky/PatrickHand-Regular.ttf` — **Patrick Hand** by FFFFFF Typeworks,
licensed under the **SIL Open Font License 1.1 (OFL)**. Used by the M6.3
sticky board for the handwritten look. The font is redistributed unmodified
with the app; OFL text: scripts.sil.org/OFL.
