#!/usr/bin/env bash
set -euo pipefail

SIZE_LIMIT_BYTES=5000000
TARGET_SIZE_BYTES=4200000
TRIM_LIMIT_SECONDS=20
OUTPUT_DIR="$(pwd)"
YTDLP_TEMPLATE='%(title)s [%(id)s].%(ext)s'

usage() {
  cat <<'EOF'
用法:
  ./yt_prepare_short.sh [选项] <URL> [URL ...]

选项:
  -o, --output-dir <目录>   输出目录，默认当前目录
  --max-size-mb <数字>     最大允许体积，默认 5
  --target-size-mb <数字>  转码目标体积，默认 4.2
  --trim-seconds <数字>    超过该时长时截取前 N 秒，默认 20
  -h, --help               显示帮助

说明:
  1. 使用 yt-dlp 下载视频
  2. 判断是否为标准 mp4: mp4 容器 + h264 视频 + aac 音频 + yuv420p
  3. 若视频超过设定秒数，自动截取前 N 秒，默认 20 秒
  4. 若视频不是标准 mp4，或者体积超过最大限制，自动转码
  5. 默认最大 5MB；5MB 以内不会因为体积再压缩
EOF
}

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

progress_log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

die() {
  printf '错误: %s\n' "$*" >&2
  exit 1
}

require_bin() {
  command -v "$1" >/dev/null 2>&1 || die "缺少依赖: $1"
}

float_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'
}

float_min() {
  awk -v a="$1" -v b="$2" 'BEGIN { if (a < b) print a; else print b }'
}

file_size_bytes() {
  wc -c < "$1" | tr -d '[:space:]'
}

mb_to_bytes() {
  awk -v mb="$1" 'BEGIN { printf "%d", mb * 1000 * 1000 }'
}

bytes_to_mb() {
  awk -v bytes="$1" 'BEGIN { printf "%.2f", bytes / 1000 / 1000 }'
}

probe_entry() {
  local file="$1"
  local section="$2"
  local entry="$3"
  ffprobe -v error -show_entries "${section}=${entry}" -of default=nk=1:nw=1 "$file"
}

probe_duration() {
  probe_entry "$1" format duration
}

has_audio_stream() {
  local file="$1"
  ffprobe -v error -select_streams a:0 -show_entries stream=index -of default=nk=1:nw=1 "$file" >/dev/null 2>&1
}

is_standard_mp4() {
  local file="$1"
  local format_name vcodec acodec pix_fmt

  format_name="$(probe_entry "$file" format format_name)"
  vcodec="$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nk=1:nw=1 "$file")"
  acodec="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nk=1:nw=1 "$file" || true)"
  pix_fmt="$(ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt -of default=nk=1:nw=1 "$file")"

  [[ "$format_name" == *mp4* ]] && [[ "$vcodec" == "h264" ]] && [[ "$acodec" == "aac" ]] && [[ "$pix_fmt" == "yuv420p" ]]
}

compute_video_kbps() {
  local target_bytes="$1"
  local duration="$2"
  local audio_kbps="$3"

  awk -v bytes="$target_bytes" -v dur="$duration" -v audio="$audio_kbps" '
    BEGIN {
      overhead = 24
      total = (bytes * 8 / dur) / 1000
      video = total - audio - overhead
      if (video < 250) video = 250
      printf "%d", video
    }
  '
}

compute_profile_bytes() {
  local index="$1"
  awk -v target="$TARGET_SIZE_BYTES" -v limit="$SIZE_LIMIT_BYTES" -v idx="$index" '
    BEGIN {
      step = 400000
      value = target - (idx * step)
      if (value > limit) value = limit - 100000
      if (value < 2200000) value = 2200000
      printf "%d", value
    }
  '
}

run_ffmpeg_with_progress() {
  local label="$1"
  local total_duration="$2"
  shift 2

  ffmpeg -hide_banner -loglevel error -nostats -progress pipe:1 "$@" 2>&1 | \
    awk -v label="$label" -v total="$total_duration" '
      BEGIN {
        FS = "="
        last_out_ms = -1
        last_speed = ""
      }

      /^out_time_ms=/ {
        out_ms = $2 + 0
        if (out_ms > last_out_ms) {
          last_out_ms = out_ms
        }
      }

      /^speed=/ {
        last_speed = $2
      }

      /^progress=/ {
        if (last_out_ms < 0) {
          next
        }

        seconds = last_out_ms / 1000000
        pct = (total > 0) ? (seconds / total * 100) : 0
        if (pct > 100) {
          pct = 100
        }

        printf "%s %.1f%% (%.1fs/%.1fs", label, pct, seconds, total
        if (last_speed != "") {
          printf ", speed=%s", last_speed
        }
        printf ")\n"
        fflush()

        if ($2 == "end") {
          printf "%s 完成\n", label
          fflush()
        }
      }

      !/^(frame|fps|stream_.*|bitrate|total_size|out_time|out_time_us|out_time_ms|dup_frames|drop_frames|speed|progress)=/ {
        if (length($0) > 0) {
          print $0
          fflush()
        }
      }
    '
}

encode_to_budget() {
  local src="$1"
  local dest="$2"
  local clip_duration="$3"
  local work_dir="$4"
  local success=1
  local target_bytes audio_kbps max_dim video_kbps vf tmp passlog size profile_idx

  for profile_idx in 0 1 2 3; do
    local audio_args=()
    target_bytes="$(compute_profile_bytes "$profile_idx")"

    case "$profile_idx" in
      0) audio_kbps=96; max_dim=1280 ;;
      1) audio_kbps=80; max_dim=1080 ;;
      2) audio_kbps=64; max_dim=960 ;;
      *) audio_kbps=48; max_dim=854 ;;
    esac

    video_kbps="$(compute_video_kbps "$target_bytes" "$clip_duration" "$audio_kbps")"
    vf="fps=30,scale=w='if(gte(iw,ih),min(${max_dim},iw),-2)':h='if(gte(iw,ih),-2,min(${max_dim},ih))':flags=lanczos"
    tmp="${work_dir}/encoded.mp4"
    passlog="${work_dir}/ffpass"

    if has_audio_stream "$src"; then
      audio_args=(-c:a aac -b:a "${audio_kbps}k" -ar 44100 -ac 2)
    else
      audio_args=(-an)
    fi

    rm -f "$tmp" "${passlog}-0.log" "${passlog}-0.log.mbtree"
    log "转码参数: target=$(bytes_to_mb "$target_bytes")MB, max=$(bytes_to_mb "$SIZE_LIMIT_BYTES")MB, max_dim=${max_dim}, video=${video_kbps}k, audio=${audio_kbps}k, clip=${clip_duration}s"

    progress_log "开始转码第 1 遍: ${max_dim}p"
    run_ffmpeg_with_progress "转码第1遍 ${max_dim}p" "$clip_duration" \
      -y -ss 0 -t "$clip_duration" -i "$src" \
      -vf "$vf" \
      -c:v libx264 -profile:v high -pix_fmt yuv420p -preset medium \
      -b:v "${video_kbps}k" -maxrate "${video_kbps}k" -bufsize "$((video_kbps * 2))k" \
      -pass 1 -passlogfile "$passlog" -an -f mp4 /dev/null

    progress_log "开始转码第 2 遍: ${max_dim}p"
    run_ffmpeg_with_progress "转码第2遍 ${max_dim}p" "$clip_duration" \
      -y -ss 0 -t "$clip_duration" -i "$src" \
      -vf "$vf" \
      -c:v libx264 -profile:v high -pix_fmt yuv420p -preset medium \
      -b:v "${video_kbps}k" -maxrate "${video_kbps}k" -bufsize "$((video_kbps * 2))k" \
      -pass 2 -passlogfile "$passlog" \
      "${audio_args[@]}" \
      -movflags +faststart "$tmp"

    rm -f "${passlog}-0.log" "${passlog}-0.log.mbtree"
    size="$(file_size_bytes "$tmp")"

    if (( size <= SIZE_LIMIT_BYTES )); then
      mv -f "$tmp" "$dest"
      success=0
      break
    fi

    log "结果仍超过 $(bytes_to_mb "$SIZE_LIMIT_BYTES")MB: ${size} bytes，继续降低参数"
  done

  return "$success"
}

download_one() {
  local url="$1"
  local temp_dir="$2"
  local downloaded download_log

  download_log="${temp_dir}/yt-dlp.log"
  : > "$download_log"

  yt-dlp \
    --newline \
    --progress \
    --print 'after_move:__YTS_FILEPATH__:%(filepath)s' \
    --merge-output-format mp4 \
    -P "$temp_dir" \
    -o "$YTDLP_TEMPLATE" \
    "$url" 2>&1 | tee "$download_log" >&2

  downloaded="$(awk -F'__YTS_FILEPATH__:' '/__YTS_FILEPATH__:/ { print $2 }' "$download_log" | tail -n 1)"

  if [[ -z "$downloaded" ]]; then
    downloaded="$(find "$temp_dir" -maxdepth 1 -type f \( -name '*.mp4' -o -name '*.mkv' -o -name '*.webm' -o -name '*.mov' -o -name '*.m4v' \) | head -n 1)"
  fi

  [[ -n "$downloaded" ]] || die "下载失败，未拿到文件路径: $url"
  [[ -f "$downloaded" ]] || die "下载完成但文件不存在: $downloaded"
  printf '%s\n' "$downloaded"
}

process_one() {
  local url="$1"
  local temp_dir downloaded filename stem final_path duration clip_duration size standard

  (
    set -euo pipefail

    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/ytprep.XXXXXX")"
    trap 'rm -rf "$temp_dir"' EXIT
    standard="no"

    log "下载: $url"
    downloaded="$(download_one "$url" "$temp_dir")"
    filename="$(basename "$downloaded")"
    stem="${filename%.*}"
    final_path="${OUTPUT_DIR}/${stem}.mp4"
    duration="$(probe_duration "$downloaded")"
    clip_duration="$(float_min "$duration" "$TRIM_LIMIT_SECONDS")"
    size="$(file_size_bytes "$downloaded")"

    if is_standard_mp4 "$downloaded"; then
      standard="yes"
    fi

    log "源文件: $filename"
    log "探测: duration=${duration}s, size=${size} bytes ($(bytes_to_mb "$size")MB), standard_mp4=${standard}, max_limit=$(bytes_to_mb "$SIZE_LIMIT_BYTES")MB"

    if [[ "$standard" == "yes" ]] && ! float_gt "$duration" "$TRIM_LIMIT_SECONDS" && (( size <= SIZE_LIMIT_BYTES )); then
      mv -f "$downloaded" "$final_path"
      log "无需处理，已输出: $final_path"
      exit 0
    fi

    encode_to_budget "$downloaded" "$final_path" "$clip_duration" "$temp_dir" || {
      local final_size
      final_size="$(file_size_bytes "$final_path" 2>/dev/null || true)"
      die "压缩后仍未稳定落到 $(bytes_to_mb "$SIZE_LIMIT_BYTES")MB 内，最后结果: ${final_size:-unknown} bytes, 文件: $final_path"
    }

    log "处理完成: $final_path"
    log "最终大小: $(file_size_bytes "$final_path") bytes ($(bytes_to_mb "$(file_size_bytes "$final_path")")MB)"
  )
}

main() {
  local urls=()

  require_bin yt-dlp
  require_bin ffmpeg
  require_bin ffprobe

  while (($# > 0)); do
    case "$1" in
      -o|--output-dir)
        shift
        (($# > 0)) || die "--output-dir 需要目录参数"
        OUTPUT_DIR="$1"
        ;;
      --max-size-mb)
        shift
        (($# > 0)) || die "--max-size-mb 需要数字参数"
        SIZE_LIMIT_BYTES="$(mb_to_bytes "$1")"
        ;;
      --target-size-mb)
        shift
        (($# > 0)) || die "--target-size-mb 需要数字参数"
        TARGET_SIZE_BYTES="$(mb_to_bytes "$1")"
        ;;
      --trim-seconds)
        shift
        (($# > 0)) || die "--trim-seconds 需要数字参数"
        TRIM_LIMIT_SECONDS="$1"
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        while (($# > 0)); do
          urls+=("$1")
          shift
        done
        break
        ;;
      -*)
        die "未知参数: $1"
        ;;
      *)
        urls+=("$1")
        ;;
    esac
    shift || true
  done

  ((${#urls[@]} > 0)) || {
    usage
    exit 1
  }

  if (( TARGET_SIZE_BYTES > SIZE_LIMIT_BYTES )); then
    TARGET_SIZE_BYTES="$SIZE_LIMIT_BYTES"
  fi

  mkdir -p "$OUTPUT_DIR"

  for url in "${urls[@]}"; do
    process_one "$url"
  done
}

main "$@"
