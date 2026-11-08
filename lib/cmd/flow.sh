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
# failed, so plan and run are not repeated.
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
    local -a ci_args=(--skip codeql)
    [[ "$full_ci" == true ]] && ci_args=()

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

    _flow_step plan env "$guardian_env" "$speed_bin" plan "${plan_args[@]}" \
    && _flow_step run "$speed_bin" --feature "$feature" run \
    && _flow_step diagnose _flow_diagnose_done_tasks \
    && _flow_step review env "$guardian_env" "$speed_bin" --feature "$feature" review \
    && _flow_step security "$speed_bin" --feature "$feature" security \
    && _flow_step integrate env "$guardian_env" MAIN_BRANCH="$base_branch" \
           "$speed_bin" --feature "$feature" integrate --yes \
    && _flow_step eval "$speed_bin" --feature "$feature" eval \
    && _flow_step ci "$speed_bin" ci ${ci_args[@]+"${ci_args[@]}"}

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
