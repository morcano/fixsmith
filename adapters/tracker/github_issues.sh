#!/usr/bin/env bash
# GitHub Issues tracker adapter — optional alternative (SPEC §4); v1 stub
# per IMPLEMENTATION_PLAN Phase 2. Sourced by tracker_load; every function
# fails loudly until implemented.

github_issues__todo() {
  die "tracker[github]: not implemented in v1 — use TRACKER=clickup or TRACKER=none"
}

tracker::create_ticket() { github_issues__todo; }
tracker::update_ticket() { github_issues__todo; }
tracker::comment() { github_issues__todo; }
tracker::attach_file() { github_issues__todo; }
tracker::find_by_tag() { github_issues__todo; }
tracker::link_pr() { github_issues__todo; }
tracker::notify() { github_issues__todo; }
