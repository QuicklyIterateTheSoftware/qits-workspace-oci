# Shared by qits-workspace-profile.sh and qits-npm-shim.sh (qits-3004). A node-routed lease
# (workspace, desk or agent) has its runner write /run/qits-node/artifacts.env — the same
# node-git-routing volume qits-3003's /run/qits-node/gitconfig already lives in — with plain
# `KEY=value` lines naming the node mirror's own addresses for the parts it serves:
# QITS_NODE_MAVEN_REPOSITORY_URL, QITS_NODE_MAVEN_CENTRAL_URL, QITS_NODE_NPM_REGISTRY_URL,
# QITS_NODE_NPM_PROXY_URL, QITS_NODE_GOPROXY. A lease that is not routed gets an EMPTY file, not a
# missing one, but this helper treats both the same.
#
# NEVER `.` THIS FILE. The runner writes it, so it is lease-supplied content, not image content the
# build has already reviewed; evaluating it as shell would let any line in it run arbitrary code in
# every login shell and every `npm`/`npx` invocation. It is read a line at a time instead, matched
# against the one key the caller asked about, and never executed.
#
# qits_node_artifact <file> <KEY>: prints KEY's value and exits 0 when the file exists, has a line
# naming exactly KEY (no quoting — the value is the rest of the line, '=' included), and that value
# is non-empty. Otherwise it prints nothing and exits 1, which is the caller's cue to keep whatever
# it already derived — unchanged from before this file existed. A missing file, an empty file, a
# key that is absent or set empty, and any other line (blank, a comment, an unrelated KEY=value) are
# all exactly that: ignored, never an error.
qits_node_artifact() {
  _qna_file=$1
  _qna_key=$2
  [ -f "$_qna_file" ] || return 1
  while IFS='=' read -r _qna_k _qna_v || [ -n "$_qna_k" ]; do
    if [ "$_qna_k" = "$_qna_key" ]; then
      [ -n "$_qna_v" ] || return 1
      printf '%s' "$_qna_v"
      return 0
    fi
  done < "$_qna_file"
  return 1
}
