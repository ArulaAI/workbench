#!/usr/bin/env bash
# flow.sh — The whole workflow for one spec, in order, as one command.
#
#   plan → run → diagnose → review → security → integrate → eval → ci
#
# Each step runs as its own `speed` process, so a step that exits does not
# end the flow without a summary. The flow stops at the first step that
# fails; later steps depend on earlier ones. It prints how long each step
# took against a time budget (10 minutes by default).
#
# Defaults keep a small feature inside the budget: a single Architect call,
# at most 2 tasks, no structural audit, SKIP_GUARDIAN=true (review and
# integrate skip their Guardian gates; plan still runs its pre-plan check but
# does not stop on a rejection), and speed ci without CodeQL. A partial
# speed ci run never pushes or opens a PR.
#
# --from STEP starts at a later step, for example after fixing the step that
# failed, so plan and run are not repeated. A run from plan first sets aside
# any earlier run of the same feature, so every full run builds afresh. The
# flow stops at review when the reviewer does not approve every task.
#
# `speed all` is the same command. With no spec file, it uses [flow] spec from
# speed.toml, and [flow] max_tasks sets the default task budget.
#
# Usage: speed flow|all [spec-file] [--from STEP] [--max-tasks N] [--budget MINUTES]
#                       [--with-audit] [--with-guardian] [--full-ci]

cmd_flow() {
    local spec_file="" max_tasks="${TOML_FLOW_MAX_TASKS:-2}" budget_min=10
    local with_audit=false with_guardian=false full_ci=false from_step=plan
    local steps="plan run diagnose review security integrate eval ci"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --from) _need_value "$@"; from_step="$2"; shift 2 ;;
            --max-tasks) _need_value "$@"; max_tasks="$2"; shift 2 ;;
            --budget) _need_value "$@"; budget_min="$2"; shift 2 ;;
            --with-audit) with_audit=true; shift ;;
            --with-guardian) with_guardian=true; shift ;;
            --full-ci) full_ci=true; shift ;;
            -*) log_error "Unknown option: $1"; exit "$EXIT_CONFIG_ERROR" ;;
            *)
                if [[ -n "$spec_file" ]]; then
                    log_error "Only one spec file: ${spec_file} and $1"
                    exit "$EXIT_CONFIG_ERROR"
                fi
                spec_file="$1"; shift ;;
        esac
    done

    spec_file="${spec_file:-${TOML_FLOW_SPEC:-}}"
    if [[ -z "$spec_file" ]]; then
        log_error "Required: a spec file, or [flow] spec in speed.toml"
        echo "Usage: speed flow|all [spec-file] [--from STEP] [--max-tasks N] [--budget MINUTES] [--with-audit] [--with-guardian] [--full-ci]"
        exit "$EXIT_CONFIG_ERROR"
    fi
    if [[ ! -f "$spec_file" && ! -f "${PROJECT_ROOT}/${spec_file}" ]]; then
        log_error "Spec file not found: ${spec_file}"
        exit "$EXIT_CONFIG_ERROR"
    fi
    if [[ ! "$max_tasks" =~ ^[1-9][0-9]*$ ]]; then
        log_error "--max-tasks must be a positive whole number, got: ${max_tasks}"
        exit "$EXIT_CONFIG_ERROR"
    fi
    case " $steps " in
        *" $from_step "*) ;;
        *) log_error "--from must be one of: ${steps}"; exit "$EXIT_CONFIG_ERROR" ;;
    esac
    if [[ ! "$budget_min" =~ ^[1-9][0-9]*$ ]]; then
        log_error "--budget must be a positive whole number of minutes, got: ${budget_min}"
        exit "$EXIT_CONFIG_ERROR"
    fi

    local feature base_branch
    feature=$(feature_name_from_spec "$spec_file")
    base_branch=$(_git symbolic-ref -q --short HEAD 2>/dev/null || true)
    if [[ -z "$base_branch" ]]; then
        log_error "speed flow needs a checked-out branch to build on (HEAD is detached)"
        exit "$EXIT_CONFIG_ERROR"
    fi

    local speed_bin="${SPEED_DIR}/speed"
    local guardian_env="SKIP_GUARDIAN=true"
    [[ "$with_guardian" == true ]] && guardian_env="SKIP_GUARDIAN=${SKIP_GUARDIAN:-false}"
    local -a plan_args=("$spec_file" --single-call --max-tasks "$max_tasks")
    [[ "$with_audit" == true ]] || plan_args+=(--skip-audit)
    # CodeQL takes minutes, so the flow skips it, but only where the project has it:
    # speed ci rejects --skip for a check it would not run.
    local -a ci_args=()
    if [[ "$full_ci" != true ]] && "$speed_bin" ci --list 2>/dev/null | grep -qx codeql; then
        ci_args=(--skip codeql)
    fi

    log_header "SPEED flow: ${feature}"
    log_info "Spec: ${spec_file} | Branch: ${base_branch} | Budget: ${budget_min} min"
    local from_note=""
    [[ "$from_step" != plan ]] && from_note=" (from ${from_step})"
    log_info "Steps: plan → run → diagnose → review → security → integrate → eval → ci${from_note}"

    # Step results, one "name<TAB>status<TAB>seconds" line each (Bash 3.2: no associative arrays).
    local results="" flow_start=$SECONDS failed_step=""

    # Steps before --from are skipped; every step from it onward runs.
    local reached=false
    _flow_step() {
        local name="$1"; shift
        [[ "$name" == "$from_step" ]] && reached=true
        if [[ "$reached" != true ]]; then
            results+="${name}"$'\t'"skipped (--from)"$'\t'"0"$'\n'
            return 0
        fi
        local started=$SECONDS rc=0
        log_header "[flow] ${name}"
        "$@" || rc=$?
        local took=$((SECONDS - started))
        if [[ $rc -eq 0 ]]; then
            results+="${name}"$'\t'"passed"$'\t'"${took}"$'\n'
            return 0
        fi
        results+="${name}"$'\t'"failed (exit ${rc})"$'\t'"${took}"$'\n'
        failed_step="$name"
        return 1
    }

    # A full run starts with no state from an earlier run of this feature;
    # speed run would otherwise reuse the old task branches instead of building.
    # Nothing is deleted: the state moves to .speed/archive/<time>/ and the
    # branches are renamed under archive/<time>/.
    _flow_archive_previous_run() {
        local feature_dir="${FEATURES_DIR}/${feature}" wt_root="${STATE_DIR}/worktrees/${feature}"
        local refs ref wt stamp count=0
        refs=$(_git for-each-ref --format='%(refname:short)' "refs/heads/speed/${feature}/")
        [[ -d "$feature_dir" || -n "$refs" ]] || return 0
        stamp=$(date +%Y%m%d-%H%M%S)
        for wt in "$wt_root"/task-*; do
            [[ -d "$wt" ]] || continue
            if ! _git worktree remove "$wt" 2>/dev/null; then
                log_error "An earlier run left uncommitted work in ${wt}. Commit or remove it, then run again."
                return 1
            fi
        done
        _git worktree prune 2>/dev/null || true
        while IFS= read -r ref; do
            [[ -n "$ref" ]] || continue
            _git branch -m "$ref" "archive/${stamp}/${ref}" || return 1
            count=$((count + 1))
        done <<< "$refs"
        if [[ -d "$feature_dir" ]]; then
            mkdir -p "${STATE_DIR}/archive/${stamp}"
            mv "$feature_dir" "${STATE_DIR}/archive/${stamp}/${feature}" || return 1
        fi
        log_info "Set aside the earlier run of ${feature}: state in .speed/archive/${stamp}/, ${count} branch(es) under archive/${stamp}/"
    }

    _flow_plan() {
        _flow_archive_previous_run || return 1
        env "$guardian_env" "$speed_bin" plan "${plan_args[@]}"
    }

    # speed run exits 0 when tasks are blocked or never started (a blocked task
    # holds back the tasks that depend on it); every later step needs them done.
    _flow_run() {
        "$speed_bin" --feature "$feature" run || return $?
        local f status not_done=""
        for f in "${FEATURES_DIR}/${feature}/tasks"/*.json; do
            [[ -f "$f" ]] || continue
            status=$(jq -r '.status // "pending"' "$f")
            [[ "$status" == done ]] || not_done+=" $(jq -r '.id' "$f") (${status})"
        done
        if [[ -n "$not_done" ]]; then
            log_error "Not every task finished:${not_done}. Run speed --feature ${feature} status for the supervisor's advice, resolve it (for example speed retry --task-id ID --context \"...\"), then run speed flow --from run"
            return 1
        fi
    }

    # speed review exits 0 when it requests changes; the flow must not go on to
    # integrate a task the reviewer rejected.
    _flow_review() {
        env "$guardian_env" "$speed_bin" --feature "$feature" review || return $?
        local f not_approved=""
        for f in "${FEATURES_DIR}/${feature}/tasks"/*.json; do
            [[ -f "$f" ]] || continue
            if [[ "$(jq -r '.status // ""' "$f")" != done \
                  || "$(jq -r '.review_verdict // ""' "$f")" == request_changes ]]; then
                not_approved+=" $(jq -r '.id' "$f")"
            fi
        done
        if [[ -n "$not_approved" ]]; then
            log_error "The reviewer did not approve task(s):${not_approved}. Address the review above, then run speed flow --from run"
            return 1
        fi
    }

    _flow_diagnose_done_tasks() {
        local tasks_dir="${FEATURES_DIR}/${feature}/tasks" f id any=false
        for f in "$tasks_dir"/*.json; do
            [[ -f "$f" ]] || continue
            [[ "$(jq -r '.status // ""' "$f")" == done ]] || continue
            id=$(jq -r '.id' "$f")
            any=true
            "$speed_bin" --feature "$feature" diagnose --task "$id" || return $?
        done
        if [[ "$any" != true ]]; then
            log_error "No done tasks to diagnose"
            return 1
        fi
    }

    _flow_step plan _flow_plan \
    && _flow_step run _flow_run \
    && _flow_step diagnose _flow_diagnose_done_tasks \
    && _flow_step review _flow_review \
    && _flow_step security "$speed_bin" --feature "$feature" security \
    && _flow_step integrate env "$guardian_env" MAIN_BRANCH="$base_branch" \
           "$speed_bin" --feature "$feature" integrate --yes \
    && _flow_step eval "$speed_bin" --feature "$feature" eval \
    && _flow_step ci "$speed_bin" --feature "$feature" ci ${ci_args[@]+"${ci_args[@]}"} \
    || true   # errexit applies to the last command of an && list; failed_step records it

    local total=$((SECONDS - flow_start)) budget=$((budget_min * 60))
    log_header "SPEED flow summary: ${feature}"
    local name status took
    while IFS=$'\t' read -r name status took; do
        [[ -n "$name" ]] || continue
        printf "  %-10s %-18s %s\n" "$name" "$status" "$(format_duration "$took")"
    done <<< "$results"
    echo ""
    if [[ $total -le $budget ]]; then
        log_result "Total: $(format_duration "$total") (within the ${budget_min} min budget)"
    else
        log_warn "Total: $(format_duration "$total"), over the ${budget_min} min budget"
    fi

    if [[ -n "$failed_step" ]]; then
        log_error "Flow stopped at ${failed_step}. See its output above, fix the cause, then run the remaining steps or speed flow again."
        exit 1
    fi
    log_success "Flow complete: ${feature} planned, built, diagnosed, reviewed, audited, integrated into ${base_branch}, evaluated and checked"
}
