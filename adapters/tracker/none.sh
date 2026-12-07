#!/usr/bin/env bash
# Log-only tracker adapter — default for demos (SPEC §4). Implements the
# tracker::* interface (see tracker_load in bin/lib.sh) with no external
# service: mutations are logged, find_by_tag never finds anything.
# Sourced by tracker_load — functions only, no side effects on source.

tracker::create_ticket() { # <title> <body> <tag> → {"id","url"}
  [ $# -eq 3 ] || die "usage: tracker::create_ticket <title> <body> <tag>"
  log "tracker[none]: create_ticket title='$1' tag='$3'"
  printf '{"id": "none-%s", "url": ""}\n' "$3"
}

tracker::update_ticket() { # <id> <status>
  [ $# -eq 2 ] || die "usage: tracker::update_ticket <id> <status>"
  log "tracker[none]: update_ticket id='$1' status='$2'"
}

tracker::comment() { # <id> <body>
  [ $# -eq 2 ] || die "usage: tracker::comment <id> <body>"
  log "tracker[none]: comment id='$1' body='$2'"
}

tracker::attach_file() { # <id> <file-path>
  [ $# -eq 2 ] || die "usage: tracker::attach_file <id> <file>"
  log "tracker[none]: attach_file id='$1' file='$2'"
}

tracker::find_by_tag() { # <tag> → never found
  [ $# -eq 1 ] || die "usage: tracker::find_by_tag <tag>"
  log "tracker[none]: find_by_tag tag='$1' → none"
  return 1
}

tracker::link_pr() { # <id> <pr-url>
  [ $# -eq 2 ] || die "usage: tracker::link_pr <id> <pr-url>"
  log "tracker[none]: link_pr id='$1' pr='$2'"
}

tracker::notify() { # <id> <text>
  [ $# -eq 2 ] || die "usage: tracker::notify <id> <text>"
  log "tracker[none]: notify id='$1' text='$2'"
}
