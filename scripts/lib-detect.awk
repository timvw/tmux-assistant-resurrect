# Shared awk assistant detector.
#
# Loaded by save-assistant-sessions.sh together with its process-tree program.
# Tests set classify_only=1 to exercise this exact production implementation
# without maintaining another copy of the patterns.

function detect_tool(line,    arg_at) {
	# Whole-array `delete word` is an extension, not POSIX awk. Clear entries
	# individually so repeated classifications also work with older BSD awk.
	for (word_index in word) delete word[word_index]
	sub(/^[ \t]+/, "", line)
	n = split(line, word, /[ \t]+/)
	if (n < 1) return ""

	first = word[1]
	sub(/^.*\//, "", first)
	# Native-install Claude exec'd by its versioned path: see detect_tool in
	# lib-detect.sh.
	if (word[1] ~ /\/claude\/versions\/[0-9]/) first = "claude"
	if (word[1] ~ /\/rovo\/generations\/.*\/atlassian_cli_rovodev$/) first = "rovo"
	tool_at = 1
	if (first == "claude" || first == "copilot" || first == "opencode" ||
	    first == "codex" || first == "pi" || first == "omp" || first == "grok" ||
	    first == "agy" || first == "vibe" || first == "vibe-rs") {
		tool = first
		# Vibe's uv shim execs the versioned `vibe-rs` binary; both map to
		# the canonical tool name `vibe`. See detect_tool in lib-detect.sh.
		if (first == "vibe-rs") tool = "vibe"
	} else if (first == "cursor-agent") {
		tool = "cursor"
	} else if (first == "rovo") {
		# Match only the interactive entry points, never acp/serve/auth.
		if (word[2] == "run") tool_at = 2
		for (arg_at = tool_at + 1; arg_at <= n; arg_at++) {
			if (word[arg_at] ~ /^--(restore|resume)$/) {
				if (arg_at < n && word[arg_at + 1] !~ /^-/) arg_at++
			} else if (word[arg_at] ~ /^--(model|config-override)$/) {
				if (++arg_at > n) return ""
			} else if (word[arg_at] !~ /^--(restore|resume|model|config-override)=/ &&
			           word[arg_at] !~ /^(--(verbose|no-verbose|interactive|yolo|disable-permission-checks)|-i)$/) {
				return ""
			}
		}
		tool = "rovo"
	} else if (first == "kiro-cli") {
		# Chat entry points only: see detect_tool in lib-detect.sh.
		if (!(n < 2 || word[2] == "chat" || word[2] ~ /^-/)) return ""
		tool = "kiro"
	} else if (first == "agent" && word[2] == "--use-system-ca" && word[3] ~ /\/index\.js$/) {
		tool = "cursor"
	} else if (first == "node" || first == "nodejs" || first == "bun" ||
	           first == "deno" || first == "bash" || first == "sh" ||
	           first == "dash" || first == "ksh" || first == "zsh") {
		if (n < 2) return ""
		tool = word[2]
		sub(/^.*\//, "", tool)
		if (tool == "cursor-agent") {
			tool = "cursor"
		} else if (tool == "agent" && word[3] == "--use-system-ca" && word[4] ~ /\/index\.js$/) {
			tool = "cursor"
		} else if (tool == "vibe-rs") {
			tool = "vibe"
		} else if (!(tool == "claude" || tool == "copilot" || tool == "opencode" ||
		             tool == "codex" || tool == "pi" || tool == "omp" || tool == "grok" ||
		             tool == "agy" || tool == "vibe")) return ""
		tool_at = 2
	} else {
		return ""
	}

	if (tool == "opencode" && word[tool_at + 1] == "run") return ""
	if (tool == "omp" && word[tool_at + 1] ~ /^__omp_worker_/) return ""
	return tool
}

classify_only {
	detected_tool = detect_tool($0)
	if (detected_tool != "") print detected_tool
	next
}
