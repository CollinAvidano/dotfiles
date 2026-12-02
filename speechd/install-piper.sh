#!/usr/bin/env bash
# Install piper TTS and make it the default speech-dispatcher output module.
# Everything lands under $HOME (no sudo): the piper binary in ~/.local/opt/piper,
# voices in ~/.local/share/piper/voices, a `piper-speak` wrapper in ~/.local/bin,
# and a user-level speech-dispatcher config in ~/.config/speech-dispatcher that
# drives piper through the stock sd_generic module. Idempotent: re-run to add
# voices or after bumping PIPER_VERSION.
#
# Usage: install-piper.sh [VOICE[:TYPE] ...]
#   VOICE  a piper voice id such as en_US-ryan-medium; browse the catalogue at
#          https://huggingface.co/rhasspy/piper-voices
#   TYPE   the speech-dispatcher voice type it answers to (MALE1, FEMALE1, ...),
#          default MALE1. The first voice listed becomes the default voice and
#          its TYPE becomes speech-dispatcher's DefaultVoiceType.
set -euo pipefail

piper_version="${PIPER_VERSION:-2023.11.14-2}"
voices_release="${PIPER_VOICES_RELEASE:-v1.0.0}"
piper_dir="$HOME/.local/opt/piper"
voice_dir="$HOME/.local/share/piper/voices"
wrapper="$HOME/.local/bin/piper-speak"
spd_conf_dir="$HOME/.config/speech-dispatcher"
sys_conf_dir="/etc/speech-dispatcher"

voice_specs=("$@")
[ "${#voice_specs[@]}" -eq 0 ] && voice_specs=(en_US-amy-medium:FEMALE1 en_US-ryan-medium:MALE1)
default_type="MALE1"
[[ "${voice_specs[0]}" == *:* ]] && default_type="${voice_specs[0]#*:}"

case "$(uname -m)" in
    x86_64 | aarch64 | armv7l) piper_arch="$(uname -m)" ;;
    *) echo "no piper release for $(uname -m)" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# --- piper binary -----------------------------------------------------------
# The release tarball unpacks to a self-contained piper/ (binary, onnxruntime,
# espeak-ng data). A stamp file records which release is installed.
if [ "$(cat "$piper_dir/.release" 2>/dev/null)" != "$piper_version" ]; then
    echo "installing piper $piper_version ($piper_arch)"
    curl -fsSL "https://github.com/rhasspy/piper/releases/download/${piper_version}/piper_linux_${piper_arch}.tar.gz" \
        -o "$tmp/piper.tar.gz"
    rm -rf "$piper_dir"
    mkdir -p "$(dirname "$piper_dir")"
    tar -xzf "$tmp/piper.tar.gz" -C "$(dirname "$piper_dir")"
    echo "$piper_version" > "$piper_dir/.release"
fi
mkdir -p "$HOME/.local/bin"
ln -sfn "$piper_dir/piper" "$HOME/.local/bin/piper"

# --- voices -----------------------------------------------------------------
mkdir -p "$voice_dir"
for spec in "${voice_specs[@]}"; do
    voice="${spec%%:*}"
    # en_US-ryan-medium lives at en/en_US/ryan/medium/ in the voices repo.
    IFS=- read -r locale name quality <<< "$voice"
    [ -n "${quality:-}" ] || { echo "bad voice id: $voice (want e.g. en_US-ryan-medium)" >&2; exit 1; }
    url="https://huggingface.co/rhasspy/piper-voices/resolve/${voices_release}/${locale%%_*}/${locale}/${name}/${quality}"
    for file in "$voice.onnx" "$voice.onnx.json"; do
        [ -s "$voice_dir/$file" ] && continue
        echo "downloading $file"
        curl -fsSL "$url/$file" -o "$tmp/$file"
        mv "$tmp/$file" "$voice_dir/$file"
    done
done

# --- piper-speak wrapper ----------------------------------------------------
# Keeps the sd_generic command line trivial and is handy on its own:
#   echo "hello" | piper-speak en_US-ryan-medium
cat > "$wrapper" <<'EOF'
#!/usr/bin/env bash
# Speak stdin with a piper voice, streaming to PulseAudio as it synthesizes.
# usage: piper-speak VOICE [RATE] [VOLUME]
#   VOICE   a voice id present in ~/.local/share/piper/voices
#   RATE    speech-dispatcher style, -100..100: 0 is normal, +100 twice as
#           fast, -100 half as fast (default 0)
#   VOLUME  speech-dispatcher style, -100..100: 100 is full (default 100)
set -euo pipefail

model="$HOME/.local/share/piper/voices/$1.onnx"
rate="${2:-0}"
volume="${3:-100}"

# Piper's length_scale is inverse speed, so 2^(-rate/100) gives a symmetric
# 2x range. paplay takes a linear volume where 65536 is 100%.
length_scale="$(awk -v r="$rate" 'BEGIN { printf "%.3f", 2 ^ (-r / 100) }')"
pa_volume="$(awk -v v="$volume" 'BEGIN { printf "%d", 65536 * (v + 100) / 200 }')"

# Piper emits headerless PCM; the sample rate lives in the voice's json sidecar.
sample_rate="$(grep -oE '"sample_rate": *[0-9]+' "$model.json" | tr -dc '0-9')"

# A distinct client name keeps PulseAudio's remembered stream volume separate
# from plain `paplay` invocations, and makes the stream easy to spot in pavucontrol.
"$HOME/.local/opt/piper/piper" -q -m "$model" --length_scale "$length_scale" --output_raw \
    | paplay --raw --format=s16le --channels=1 --rate="$sample_rate" --volume="$pa_volume" \
        --client-name=piper-speak
EOF
chmod +x "$wrapper"

# --- speech-dispatcher user config ------------------------------------------
# speech-dispatcher reads ~/.config/speech-dispatcher *instead of* /etc when it
# exists, so seed it from the system copy the first time through.
mkdir -p "$spd_conf_dir"
[ -e "$spd_conf_dir/speechd.conf" ] || cp "$sys_conf_dir/speechd.conf" "$spd_conf_dir/"
for sub in modules clients; do
    [ -d "$spd_conf_dir/$sub" ] || cp -r "$sys_conf_dir/$sub" "$spd_conf_dir/"
done

{
    cat <<EOF
# speech-dispatcher output module driving piper TTS through sd_generic.
# Generated by ~/.dotfiles/speechd/install-piper.sh -- re-run it to add voices.
Debug 0

# sd_generic escapes single quotes inside \$DATA, so the printf is shell-safe.
# Piper has no pitch control, so \$PITCH is simply unused.
GenericExecuteSynth \\
"printf %s \\'\$DATA\\' | $wrapper \$VOICE \$RATE \$VOLUME"

GenericCmdDependency "paplay"

# sd_generic computes \$RATE as speechd_rate * Multiply/100 + Add (Multiply is
# an integer scaled by 100 -- dotconf has no floats), which is too coarse to
# map onto piper's length_scale directly. So pass speechd's own -100..100 rate
# and volume through untouched and let piper-speak do the mapping.
GenericRateAdd              0
GenericRateMultiply         100
GenericRateForceInteger     1
GenericVolumeAdd            0
GenericVolumeMultiply       100
GenericVolumeForceInteger   1

# Without a GenericLanguage entry sd_generic recodes text to iso-8859-1;
# piper wants utf-8. Both the bare language and the region form are listed
# because sd_generic tries the exact code first, then the part before the dash.
EOF
    declare -A seen_lang=()
    for spec in "${voice_specs[@]}"; do
        locale="${spec%%-*}"
        for lang in "${locale%%_*}" "$(tr '_A-Z' '-a-z' <<< "$locale")"; do
            [ -n "${seen_lang[$lang]:-}" ] && continue
            seen_lang[$lang]=1
            echo "GenericLanguage \"$lang\" \"$lang\" \"utf-8\""
        done
    done
    echo
    for spec in "${voice_specs[@]}"; do
        voice="${spec%%:*}"
        type="MALE1"
        [[ "$spec" == *:* ]] && type="${spec#*:}"
        locale="${voice%%-*}"
        for lang in "${locale%%_*}" "$(tr '_A-Z' '-a-z' <<< "$locale")"; do
            echo "AddVoice \"$lang\" \"$type\" \"$voice\""
        done
    done
    echo
    echo "DefaultVoice \"${voice_specs[0]%%:*}\""
} > "$spd_conf_dir/modules/piper-generic.conf"

# Replace our managed block in speechd.conf. Ours must be the only live
# DefaultModule / DefaultVoiceType, so any others get commented out first.
#
# piper must be the *first* AddModule: Qt's QTextToSpeech speechd plugin (QGC
# and other Qt apps) ignores DefaultModule and instead picks the first voice of
# the first listed module that matches the system locale. Only clients that
# never choose a module (spd-say, Orca by default) honour DefaultModule -- and
# those ask for DefaultVoiceType, so it has to match the first voice's type or
# they would land on a different voice than Qt clients.
conf="$spd_conf_dir/speechd.conf"
sed -i '/^# >>> piper >>>/,/^# <<< piper <<</d' "$conf"
sed -i -E 's/^([[:space:]]*Default(Module|VoiceType)[[:space:]])/#\1/' "$conf"
{
    echo "# >>> piper >>> managed by ~/.dotfiles/speechd/install-piper.sh"
    echo 'AddModule "piper"     "sd_generic"   "piper-generic.conf"'
    # Listing any AddModule turns off auto-discovery, so keep espeak-ng as a fallback.
    for dir in /usr/lib/speech-dispatcher-modules /usr/libexec/speech-dispatcher-modules; do
        if [ -x "$dir/sd_espeak-ng" ]; then
            echo 'AddModule "espeak-ng" "sd_espeak-ng" "espeak-ng.conf"'
            break
        fi
    done
    echo 'DefaultModule piper'
    echo "DefaultVoiceType \"$default_type\""
    echo "# <<< piper <<<"
} >> "$conf"

# --- restart and smoke-test -------------------------------------------------
if systemctl --user is-active --quiet speech-dispatcher 2>/dev/null; then
    systemctl --user restart speech-dispatcher
else
    pkill -u "$(id -u)" -x speech-dispatch || true    # respawns on the next client connect
fi
spd-say -O
spd-say -w -o piper "Piper is now the default speech dispatcher voice."
