#!/usr/bin/env bash
# gpu-monitor — real-time GPU + system monitor for llama.cpp inference
# Usage: gpu-monitor [refresh_seconds]   default: 2

REFRESH=${1:-2}
LLAMA_PORT=8080

# ── ANSI ──────────────────────────────────────────────────────────────────────
B='\033[1m'   D='\033[2m'   NC='\033[0m'
R='\033[31m'  Y='\033[33m'  G='\033[32m'
C='\033[36m'  M='\033[35m'  BL='\033[34m'  W='\033[37m'

# ── Helpers ───────────────────────────────────────────────────────────────────

bar() {   # bar <val> <max> <width>
    local val=$1 max=$2 w=$3
    (( max <= 0 )) && max=1
    (( val <  0 )) && val=0
    (( val > max )) && val=$max
    local pct=$(( val * 100 / max ))
    local f=$(( pct * w / 100 ))
    local e=$(( w - f ))
    local col
    if   (( pct >= 90 )); then col=$R
    elif (( pct >= 70 )); then col=$Y
    else                       col=$G
    fi
    printf "${col}"
    for (( i=0; i<f; i++ )); do printf '█'; done
    printf "${D}${W}"
    for (( i=0; i<e; i++ )); do printf '░'; done
    printf "${NC} %3d%%" "$pct"
}

hline() {   # hline <n> [char='─']
    local n=$1 c=${2:-─} s=''
    for (( i=0; i<n; i++ )); do s+="$c"; done
    printf '%s' "$s"
}

mib() {
    awk -v m="$1" 'BEGIN { if (m >= 1024) printf "%.1f GB", m/1024; else printf "%d MiB", m }'
}

trim()   { local v; read -r v <<< "$*"; printf '%s' "$v"; }
is_num() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }

temp_color() {
    if   (( $1 >= 80 )); then printf '%s' "$R"
    elif (( $1 >= 70 )); then printf '%s' "$Y"
    else                      printf '%s' "$G"
    fi
}

pwr_color() {
    if   (( $1 >= 90 )); then printf '%s' "$R"
    elif (( $1 >= 70 )); then printf '%s' "$Y"
    else                      printf '%s' "$G"
    fi
}

# ── State (persists across render calls) ─────────────────────────────────────
PREV_DECODED=-1
PREV_CPU_IDLE=0
PREV_CPU_TOTAL=0

# ── Main render ───────────────────────────────────────────────────────────────

render() {
    local ts; ts=$(date '+%Y-%m-%d  %H:%M:%S')

    # Terminal dimensions ─────────────────────────────────────────────────────
    local cols=$COLS
    (( cols < 40 )) && cols=40

    # bar_w: label(12) + bar + pct(5) + right_info(22) ≤ cols
    local bar_w=$(( cols - 39 ))
    (( bar_w < 10 )) && bar_w=10

    # Full-width separator (2-space indent + (cols-2) chars = cols total)
    local SEP; SEP=$(hline $(( cols - 2 )) '─')

    # Data collection ─────────────────────────────────────────────────────────
    local smi_out
    smi_out=$(nvidia-smi \
        --query-gpu=index,name,temperature.gpu,utilization.gpu,utilization.memory,\
memory.used,memory.total,power.draw,power.limit,clocks.gr,clocks.mem \
        --format=csv,noheader,nounits 2>/dev/null) || {
        printf "\n  ${R}nvidia-smi unavailable — is the NVIDIA driver loaded?${NC}\n"
        return
    }

    declare -A throttle_map
    while IFS=, read -r t_idx t_pwr t_hw t_therm; do
        t_idx=$(trim "$t_idx")
        local reasons=""
        [[ "$(trim "$t_pwr")"   == "Active" ]] && reasons+="power-cap "
        [[ "$(trim "$t_hw")"    == "Active" ]] && reasons+="hw-slowdown "
        [[ "$(trim "$t_therm")" == "Active" ]] && reasons+="thermal "
        throttle_map[$t_idx]="${reasons:-none}"
    done < <(nvidia-smi \
        --query-gpu=index,clocks_throttle_reasons.sw_power_cap,\
clocks_throttle_reasons.hw_slowdown,clocks_throttle_reasons.sw_thermal_slowdown \
        --format=csv,noheader 2>/dev/null)

    local vram_procs
    vram_procs=$(nvidia-smi --query-compute-apps=pid,used_memory,name \
        --format=csv,noheader,nounits 2>/dev/null)

    local rt ra ru sw_t sw_f sw_u
    rt=$(awk '/^MemTotal/{print int($2/1024)}'     /proc/meminfo)
    ra=$(awk '/^MemAvailable/{print int($2/1024)}' /proc/meminfo)
    ru=$(( rt - ra ))
    sw_t=$(awk '/^SwapTotal/{print int($2/1024)}' /proc/meminfo)
    sw_f=$(awk '/^SwapFree/{print int($2/1024)}'  /proc/meminfo)
    sw_u=$(( sw_t - sw_f ))

    local cpu_idle cpu_total cpu_pct ncpu
    read -r cpu_idle cpu_total < <(awk '/^cpu /{idle=$5; tot=0; for(i=2;i<=NF;i++) tot+=$i;
                            print idle, tot; exit}' /proc/stat)
    if (( PREV_CPU_TOTAL > 0 )); then
        local d_total=$(( cpu_total - PREV_CPU_TOTAL ))
        local d_idle=$(( cpu_idle - PREV_CPU_IDLE ))
        (( d_total > 0 )) && cpu_pct=$(( (d_total - d_idle) * 100 / d_total )) || cpu_pct=0
    else
        cpu_pct=0
    fi
    PREV_CPU_IDLE=$cpu_idle
    PREV_CPU_TOTAL=$cpu_total
    ncpu=$(nproc)

    local llama_props="" llama_slots=""
    llama_props=$(curl -sf --max-time 1 "http://localhost:${LLAMA_PORT}/props" 2>/dev/null || true)
    llama_slots=$(curl -sf --max-time 1 "http://localhost:${LLAMA_PORT}/slots" 2>/dev/null || true)

    # Header box ──────────────────────────────────────────────────────────────
    # Visible prefix: "  GPU MONITOR  " — 16 chars
    local inner=$(( cols - 2 ))
    local hdr_pad=$(( inner - 16 - ${#ts} ))
    (( hdr_pad < 1 )) && hdr_pad=1
    local htop; htop=$(hline "$inner" '─')
    printf "${B}${C}┌%s┐${NC}\n" "$htop"
    printf "${B}${C}│${NC}  ${B}GPU MONITOR${NC}  %*s%s${B}${C}│${NC}\n" "$hdr_pad" "" "$ts"
    printf "${B}${C}└%s┘${NC}\n\n" "$htop"

    # Per-GPU blocks ──────────────────────────────────────────────────────────
    local any_gpu=0
    while IFS=, read -r idx name temp util_g util_m mem_u mem_t pwr_d pwr_l clk_g clk_m; do
        idx=$(trim "$idx");    name=$(trim "$name");   temp=$(trim "$temp")
        util_g=$(trim "$util_g"); util_m=$(trim "$util_m")
        mem_u=$(trim "$mem_u");   mem_t=$(trim "$mem_t")
        pwr_d=$(trim "$pwr_d");   pwr_l=$(trim "$pwr_l")
        clk_g=$(trim "$clk_g");   clk_m=$(trim "$clk_m")

        printf "  ${B}${BL}▸ GPU %s${NC}  %s\n" "$idx" "$name"
        printf "  ${D}%s${NC}\n" "$SEP"

        printf "  ${B}Compute ${NC}  "; bar "$util_g" 100 "$bar_w"; printf "\n"
        printf "  ${B}VRAM    ${NC}  "; bar "$mem_u"  "$mem_t" "$bar_w"
        printf "  ${B}  %s${NC} / %s\n" "$(mib "$mem_u")" "$(mib "$mem_t")"
        printf "  ${B}Mem BW  ${NC}  "; bar "$util_m" 100 "$bar_w"; printf "\n"

        local tc; tc=$(temp_color "$temp")
        printf "  ${B}Temp    ${NC}  ${tc}${B}%s°C${NC}" "$temp"
        if is_num "$pwr_d" && is_num "$pwr_l"; then
            local pd pl pp pc
            pd=${pwr_d%.*}; pl=${pwr_l%.*}
            pp=0; (( pl > 0 )) && pp=$(( pd * 100 / pl ))
            pc=$(pwr_color "$pp")
            printf "            ${B}Power${NC}  ${pc}${B}%.0fW${NC} / %.0fW  ${D}(%d%%)${NC}" \
                "$pwr_d" "$pwr_l" "$pp"
        fi
        printf "\n"

        printf "  ${B}Clocks  ${NC}  ${C}%s MHz${NC} SM   ${C}%s MHz${NC} MEM\n" "$clk_g" "$clk_m"

        local throttle="${throttle_map[$idx]:-}"
        if [[ -n "$throttle" ]]; then
            if [[ "$throttle" == "none" ]]; then
                printf "  ${B}Throttle${NC}  ${G}none${NC}\n"
            else
                printf "  ${B}Throttle${NC}  ${R}${B}%s${NC}\n" "${throttle% }"
            fi
        fi

        if [[ -n "$vram_procs" ]]; then
            local first_vp=1
            while IFS=, read -r vp_pid vp_mem vp_name; do
                [[ -z "$(trim "$vp_pid")" ]] && continue
                vp_pid=$(trim "$vp_pid"); vp_mem=$(trim "$vp_mem"); vp_name=$(trim "$vp_name")
                (( first_vp )) && printf "  ${B}VRAM by ${NC}  " || printf "            "
                printf "${D}PID ${C}%-7s${NC}  ${M}%-10s${NC}  ${D}%s${NC}\n" \
                    "$vp_pid" "$(mib "$vp_mem")" "$vp_name"
                first_vp=0
            done <<< "$vram_procs"
        fi

        printf "\n"
        any_gpu=1
    done <<< "$smi_out"

    (( any_gpu )) || printf "  ${D}No GPUs found.${NC}\n\n"

    # System ──────────────────────────────────────────────────────────────────
    printf "  ${B}${BL}▸ SYSTEM${NC}\n"
    printf "  ${D}%s${NC}\n" "$SEP"
    printf "  ${B}RAM     ${NC}  "; bar "$ru" "$rt" "$bar_w"
    printf "  ${B}%s${NC} / %s\n" "$(mib "$ru")" "$(mib "$rt")"
    if (( sw_t > 0 )); then
        printf "  ${B}Swap    ${NC}  "; bar "$sw_u" "$sw_t" "$bar_w"
        printf "  ${B}%s${NC} / %s\n" "$(mib "$sw_u")" "$(mib "$sw_t")"
    fi
    printf "  ${B}CPU     ${NC}  "; bar "$cpu_pct" 100 "$bar_w"
    printf "  ${D}%d cores${NC}\n\n" "$ncpu"

    # Llama server ────────────────────────────────────────────────────────────
    if [[ -n "$llama_props" ]]; then
        local model_alias total_slots active_slots current_decoded=0
        model_alias=$(python3 -c "
import json,sys; p=json.load(sys.stdin); print(p.get('model_alias',''))
" <<< "$llama_props" 2>/dev/null)
        total_slots=$(python3 -c "
import json,sys; p=json.load(sys.stdin); print(p.get('total_slots',0))
" <<< "$llama_props" 2>/dev/null)
        active_slots=0

        if [[ -n "$llama_slots" ]]; then
            read -r active_slots current_decoded < <(python3 -c "
import json, sys
slots = json.load(sys.stdin)
active  = sum(1 for s in slots if s.get('is_processing', False))
decoded = sum(s['next_token'][0].get('n_decoded', 0)
              for s in slots if s.get('next_token'))
print(active, decoded)
" <<< "$llama_slots" 2>/dev/null)
        fi

        local tps=""
        if (( PREV_DECODED >= 0 && current_decoded >= PREV_DECODED )); then
            local delta=$(( current_decoded - PREV_DECODED ))
            (( delta > 0 )) && tps=$(awk -v d="$delta" -v r="$REFRESH" \
                'BEGIN { printf "%.1f", d/r }')
        fi
        PREV_DECODED=$current_decoded

        printf "  ${B}${BL}▸ LLAMA SERVER${NC}  ${D}:%s${NC}\n" "$LLAMA_PORT"
        printf "  ${D}%s${NC}\n" "$SEP"
        printf "  ${B}Model   ${NC}  ${D}%s${NC}\n" "${model_alias:-unknown}"

        if [[ -n "$tps" ]]; then
            printf "  ${B}Tok/s   ${NC}  ${G}${B}%s${NC} t/s\n" "$tps"
        else
            printf "  ${B}Tok/s   ${NC}  ${D}idle${NC}\n"
        fi

        if [[ -n "$total_slots" ]] && (( total_slots > 0 )); then
            local slot_col=$G
            (( active_slots == total_slots )) && slot_col=$R
            (( active_slots > 0 && active_slots < total_slots )) && slot_col=$Y
            printf "  ${B}Slots   ${NC}  ${slot_col}${B}%s${NC} / %s active\n" \
                "$active_slots" "$total_slots"
        fi

        printf "\n"
    fi

    # Top processes ────────────────────────────────────────────────────────────
    local found=0
    local cmd_w=$(( cols - 46 ))   # PID(7) + CPU(7) + RAM(7) + fixed labels = ~46
    (( cmd_w < 10 )) && cmd_w=10
    local proc_lines=""
    while IFS= read -r proc; do
        [[ -z "$proc" ]] && continue
        local pid cpu_p rss cmd
        pid=$(awk  '{print $2}' <<< "$proc")
        cpu_p=$(awk '{print $3}' <<< "$proc")
        rss=$(awk  '{print $6}' <<< "$proc")
        cmd=$(awk  '{for(i=11;i<=NF;i++) printf "%s ", $i}' <<< "$proc" \
            | xargs | cut -c1-"$cmd_w")
        local rss_mb=$(( rss / 1024 ))
        # Skip idle processes (0.0% CPU and < 100M RAM)
        [[ "$cpu_p" == "0.0" ]] && (( rss_mb < 100 )) && continue
        proc_lines+="$(printf "  ${G}*${NC}  PID ${C}%-7s${NC}  CPU ${Y}%5s%%${NC}  RAM ${M}%5dM${NC}  ${D}%s${NC}" \
            "$pid" "$cpu_p" "$rss_mb" "$cmd")"$'\n'
        (( found++ )) || true
    done < <(ps aux --sort=-%cpu 2>/dev/null \
        | awk 'NR>1 && $2 != PROCINFO["pid"] && $11 !~ /^(\/usr\/lib|\/lib|awk|ps|head)/' \
        | head -10)

    if (( found )); then
        printf "  ${B}${BL}▸ TOP PROCESSES${NC}\n"
        printf "  ${D}%s${NC}\n" "$SEP"
        printf '%s' "$proc_lines"
        printf "\n"
    fi

    printf "  ${D}refresh: ${REFRESH}s  ·  ↑↓ scroll  ·  q/Ctrl-C quit${NC}\n"
}

# ── Entry point ───────────────────────────────────────────────────────────────

SCROLL=0
_RENDER_TMP="/tmp/gpu-monitor-$$"

cleanup()      { rm -f "$_RENDER_TMP"; stty echo 2>/dev/null; tput cnorm; tput rmcup; exit 0; }
handle_winch() { SCROLL=0; }

trap cleanup      INT TERM
trap handle_winch WINCH

stty -echo
tput smcup
tput civis
clear

while true; do
    ROWS=$(tput lines)
    COLS=$(tput cols)

    render > "$_RENDER_TMP"
    TOTAL_LINES=$(wc -l < "$_RENDER_TMP")

    # Clamp scroll to valid range
    max_scroll=$(( TOTAL_LINES - ROWS ))
    (( max_scroll < 0 )) && max_scroll=0
    (( SCROLL > max_scroll )) && SCROLL=$max_scroll
    (( SCROLL < 0 )) && SCROLL=0

    tput home
    awk -v start="$((SCROLL+1))" -v rows="$ROWS" -v el=$'\033[K' \
        'NR>=start && NR<start+rows {print $0 el}' "$_RENDER_TMP"
    tput ed

    # Wait for keypress or refresh timeout
    key=""
    if read -rsn1 -t "$REFRESH" key 2>/dev/null; then
        # Process this key + drain any queued repeats before re-rendering
        while true; do
            if [[ "$key" == $'\033' ]]; then
                read -rsn2 -t 0.1 rest 2>/dev/null || true
                case "$rest" in
                    '[A') (( SCROLL-- )) || true ;;
                    '[B') (( SCROLL++ )) || true ;;
                    '[5')
                        read -rsn1 -t 0.1 _ 2>/dev/null || true
                        (( SCROLL -= ROWS / 2 )) || true ;;
                    '[6')
                        read -rsn1 -t 0.1 _ 2>/dev/null || true
                        (( SCROLL += ROWS / 2 )) || true ;;
                esac
            elif [[ "$key" == 'q' ]]; then
                cleanup
            fi
            # Check for more queued input (10ms timeout)
            key=""
            read -rsn1 -t 0.01 key 2>/dev/null || break
        done
    fi
done
