#!/usr/bin/env bash
# mlx - mlx_lm.server staging script (bash port of llm / llama-server).
# config.txt, -a arguments and thinking.txt hold mlx_lm.server flags
# (ref_dir/model_dir substitutions still expanded). Everything (MCP
# proxy included) lives in this one file; there are no helper scripts.

set -e # exit on command error

if [[ $# -eq 0 ]]; then
	echo "Error: No arguments found (use '-h' for more info)" >&2
	exit 1
fi

# default ref_dir (mlx equivalent of llm's /usr/local/llm)
ref_dir="/usr/local/mlx"

# relative to ref_dir
thinking_file="thinking.txt"
thinking_enabled=0

# mcp config vars
skip_to_mcp=0
ref_mcp="mcp-server-config.json"
mcp_enabled=0
mcp_fp=""
mcp_port="8034"

# additional configs
add_configs=""

# Prompt and return 0 only on y/Y (bash equivalent of zsh `read -q`).
confirm_yes() {
	local reply=""
	printf "%s" "$1"
	IFS= read -r -n 1 reply || true
	case "$reply" in
		y|Y) return 0 ;;
		*) return 1 ;;
	esac
}

# mlx_lm.server has no --version flag: try it anyway (mocks/wrappers),
# then the interpreter in its shebang + importlib.metadata, then --help.
print_server_version() {
	local server_path="" server_interp="" server_ver="" ver_out=""
	server_path=$(command -v mlx_lm.server 2>/dev/null || true)
	if [[ -z "$server_path" ]]; then
		echo "mlx_lm.server not found in PATH" >&2
		return 0
	fi
	ver_out=$(mlx_lm.server --version 2>&1 || true)
	case "$ver_out" in
		*"usage:"*|"") ;;
		*) printf "%s\n" "$ver_out" | head -n 1; return 0 ;;
	esac
	server_interp=$(head -n 1 "$server_path" 2>/dev/null | awk '{prog=$1; sub(/^#!/,"",prog); if (prog ~ /\/env$/) print $2; else print prog}' || true)
	if [[ -n "$server_interp" && -x "$server_interp" ]]; then
		server_ver=$("$server_interp" -c 'import importlib.metadata; print(importlib.metadata.version("mlx-lm"))' 2>/dev/null || true)
	fi
	if [[ -n "$server_ver" ]]; then
		echo "$server_ver"
		return 0
	fi
	mlx_lm.server --help 2>&1 | head -n 1 || true
}

# Start mcp-proxy in the background, wait for its server URLs, and
# arrange cleanup. Used for both -m (standalone) and -s (with server).
start_mcp_proxy() {
	local i
	if ! command -v uvx >/dev/null 2>&1; then
		echo "Error: uvx not found in PATH (required for mcp-proxy)" >&2
		exit 1
	fi
	echo "Starting mcp-proxy with $mcp_fp..."

	# Make a log file and make uvx a background process
	mcp_log=$(mktemp)
	uvx --with "mcp<2" mcp-proxy --named-server-config "$mcp_fp" \
		--allow-origin "*" --port "$mcp_port" --stateless > "$mcp_log" 2>&1 &
	mcp_pid=$!

	# Cleanup on exit -- set up before waiting, so an interrupt
	# during startup cannot orphan the proxy or leak the log file
	trap "kill $mcp_pid 2>/dev/null; rm -f $mcp_log" EXIT INT TERM

	# Wait for URLs to appear in output (stop early if uvx died;
	# only the trailing /sse path segment is rewritten to /mcp, so
	# server names containing "sse" are preserved)
	mcp_urls=""
	for i in $(seq 1 30); do
		mcp_urls=$(grep -o 'http://[^ ]*/servers/[^ ]*' "$mcp_log" 2>/dev/null | sed 's|/sse$|/mcp|' || true)
		[[ -n "$mcp_urls" ]] && break
		kill -0 $mcp_pid 2>/dev/null || break
		sleep 1
		echo "Loading... (waited $i second(s))"
	done

	if [[ -z "$mcp_urls" ]]; then
		echo -e "\nFailed to launch MCP servers. Exiting...\n" >&2
		echo "--- mcp-proxy output ---" >&2
		cat "$mcp_log" >&2
		exit 1
	fi

	echo -e "\n\n\n"
	echo "Set the following MCP server urls inside your MCP client:"
	echo "(mlx_lm.server has no webui/MCP proxy of its own; it serves /v1/chat/completions)"
	printf "%s\n" "$mcp_urls"
	echo -e "\n\n\n"
}

# Resolve $ref_mcp (first case-insensitive match) into
# the scalar global $mcp_fp ("" when absent).
load_mcp_configs() {
	mcp_fp=""
	if [[ -d "$ref_dir" ]]; then
		mcp_fp=$(find "$ref_dir" -maxdepth 1 -type f -iname "$ref_mcp" -print 2>/dev/null | head -n 1)
	fi
}

translate_config() {
	local tok="" val="" tmpl_content=""
	config_args=()
	chat_template_file=""
	set -f
	local config_parse
	config_parse=$(printf "%s" "$config" | tr '\n\r\t' '   ')
	if ! eval "set -- $config_parse"; then
		set +f
		echo "Error: Unable to parse config: $config" >&2
		exit 1
	fi
	set +f
	while [[ $# -gt 0 ]]; do
		tok="$1"
		shift
		case "$tok" in
			--chat-template-file=*)
				val="${tok#*=}"
				if [[ -n "$val" && -s "$val" ]]; then
					tmpl_content=$(cat "$val")
					chat_template_file="$val"
					config_args[${#config_args[@]}]="--chat-template"
					config_args[${#config_args[@]}]="$tmpl_content"
				else
					echo "Error: Cannot find $val. Continuing without chat template..." >&2
				fi
				;;
			--chat-template-file)
				val=""
				if [[ $# -gt 0 && "$1" != --* ]]; then
					val="$1"
					shift
				fi
				if [[ -n "$val" && -s "$val" ]]; then
					tmpl_content=$(cat "$val")
					chat_template_file="$val"
					config_args[${#config_args[@]}]="--chat-template"
					config_args[${#config_args[@]}]="$tmpl_content"
				else
					echo "Error: Cannot find $val. Continuing without chat template..." >&2
				fi
				;;
			*)
				config_args[${#config_args[@]}]="$tok"
				;;
		esac
	done
}

while getopts ":hvdr:c:o:sp:ta:m" opt; do
	case "$opt" in
		h)
			echo "Usage: mlx [-h | -v | -d | -r | -c | -o | -s | -p | -t | -a | -m] [model dir]"
			echo "    -h -> prints help"
			echo "    -v -> prints version"
			echo "    -d -> prints reference directory"
			echo "    -r [dir] -> temporarily set reference directory"
			echo "    -c [dir] -> prints the config (input an invalid dir for default)"
			echo "    -o [dir] -> override/add default config file to ref_dir/dir"
			echo "    -s -> enable MCP servers defined in ref_mcp (via mcp-proxy)"
			echo "    -p [port] -> change MCP proxy port"
			echo "    -t -> force enable thinking using info inside thinking.txt"
			echo "    -a [configs] -> append configs as parameters"
			echo "    -m -> start MCP servers without launching mlx_lm.server"

			echo ""

			echo "Models are directories inside $ref_dir"
			echo "    - Should contain MLX model weights (.safetensors and config.json), tokenizer files, and config.txt"
			echo "    - Or pass a local model path, or a Hugging Face repo id (org/model)"
			echo "    - config.txt holds mlx_lm.server flags; ref_dir and model_dir tokens are expanded"
			echo "    - --chat-template-file <path> in config.txt is translated to --chat-template with the file's contents"

			echo ""

			echo "Available models:"
			if [[ -d "$ref_dir" ]]; then
				find "$ref_dir" -mindepth 1 -maxdepth 1 -type d ! -name templates
			else
				echo "(none - reference directory not found: $ref_dir)"
			fi
			exit 0
			;;
		v)
			echo "Copyright (c) 2026 brandonfglx and licensed under the MIT license"
			echo "mlx (mlx_lm.server staging script) v1.0.1"
			echo -e "\nRunning mlx_lm.server version:"
			print_server_version
			exit 0
			;;
		d)
			echo "Current reference directory: $ref_dir"
			exit 0
			;;
		r)
			ref_dir="$OPTARG"
			;;
		c)
			if [[ -f "$ref_dir/$OPTARG/config.txt" ]]; then
				echo "Config for $OPTARG:"
				cat "$ref_dir/$OPTARG/config.txt"
			elif [[ -f "$ref_dir/default-config.txt" ]]; then
				echo "Default config:"
				cat "$ref_dir/default-config.txt"
			else
				echo "ERROR: No config found."
				exit 1
			fi

			exit 0
			;;
		o)
			default_cfg=""
			if [[ -f "$ref_dir/default-config.txt" ]]; then
				default_cfg="$ref_dir/default-config.txt"
			fi

			target_cfg="$ref_dir/$OPTARG/config.txt"
			if [[ -f "$target_cfg" ]]; then
				if ! confirm_yes "Confirm [y/N] override config.txt -> "; then
					echo -e "\nExecution aborted."
					exit 0
				fi
				echo ""
			fi

			mkdir -p "$(dirname "$target_cfg")"
			if [[ -n "$default_cfg" ]]; then
				cat "$default_cfg" > "$target_cfg"
				echo "Successfully written config file: $default_cfg -> $target_cfg"
			else
				echo "ERROR: No default config found." >&2
				exit 1
			fi
			exit 0
			;;
		s)
			mcp_enabled=1
			;;
		p)
			mcp_port="$OPTARG"
			;;
		t)
			thinking_enabled=1
			;;
		a)
			add_configs="$OPTARG"
			;;
		m)
			skip_to_mcp=1
			;;
		\?)
			echo "Error: Invalid flag -> -$OPTARG" >&2
			exit 1
			;;
		:)
			echo "Error: Missing argument for flag -> -$OPTARG" >&2
			exit 1
			;;
	esac
done

if [[ $skip_to_mcp -ne 0 ]]; then
	load_mcp_configs

	if [[ -z "$mcp_fp" ]]; then
		echo "Error: Cannot find $ref_mcp in $ref_dir. Exiting without MCP servers..." >&2
		exit 1
	fi

	start_mcp_proxy

	echo "Now running until shutdown using ctrl+c..."
	wait
	exit 0
fi

shift $((OPTIND - 1))

model_dir="$1"
config=""

if [[ -z "$model_dir" ]]; then
	echo "Error: No model directory given (use '-h' for more info)" >&2
	exit 1
fi

# Resolve the model: a directory inside ref_dir, a local path, or
# (when it contains a '/') a Hugging Face repo id passed verbatim to
# mlx_lm.server --model, which downloads/loads it.
model_file=""
model_local_dir=""
if [[ -d "$ref_dir/$model_dir" ]]; then
	model_local_dir="$ref_dir/$model_dir"
	model_file="$model_local_dir"
elif [[ -d "$model_dir" ]]; then
	model_local_dir="$model_dir"
	model_file="$model_local_dir"
else
	case "$model_dir" in
		*/*)
			model_file="$model_dir"
			;;
		*)
			echo "Error: No MLX model found in $ref_dir/$model_dir" >&2
			echo "Tip: Use a model directory inside ref_dir, a local MLX model path, or a Hugging Face repo id (org/model)" >&2
			exit 1
			;;
	esac
fi

# MLX models are safetensors directories (+ config.json), not .gguf.
if [[ -n "$model_local_dir" ]]; then
	weights_file=$(find "$model_local_dir" -maxdepth 1 -type f -iname "*.safetensors" -print 2>/dev/null | head -n 1)
	if [[ -z "$weights_file" || ! -f "$model_local_dir/config.json" ]]; then
		echo "Error: No MLX model weights (.safetensors and config.json) found in $model_local_dir" >&2
		exit 1
	fi
fi

# apply config and replace ref vars
if [[ -n "$model_local_dir" && -f "$model_local_dir/config.txt" ]]; then
	config=$(cat "$model_local_dir/config.txt")

	# replace reference variables
	config="${config//ref_dir/$ref_dir}"
	config="${config//model_dir/$model_dir}"
elif [[ -n "$model_local_dir" ]]; then
	echo "Error: No config.txt file found in $model_local_dir. Continuing without config..." >&2
	echo "Tip: Use '-c' to get config.txt format or '-o $model_dir' to write a default config.txt at directory" >&2
fi

# apply additional configs
if [[ -n "$add_configs" ]]; then
	# replace reference variables
	add_configs="${add_configs//ref_dir/$ref_dir}"
	add_configs="${add_configs//model_dir/$model_dir}"

	config="$config $add_configs"
fi

# enable mcp servers (proxy is started below,
# just before launch, as in llm; the flags themselves have no
# mlx_lm.server equivalent and are not passed to the server)
if [[ $mcp_enabled -ne 0 ]]; then
	load_mcp_configs

	if [[ -z "$mcp_fp" ]]; then
		echo "Error: Cannot find $ref_mcp in $ref_dir. Continuing without MCP servers..." >&2
	else
		echo "INFO: MCP servers will be started via mcp-proxy before launch."
	fi
fi

# enable thinking (contents are flags appended to the config)
if [[ $thinking_enabled -ne 0 ]]; then
	if [[ -f "$ref_dir/$thinking_file" ]]; then
		config="$config $(cat "$ref_dir/$thinking_file")"
	else
		echo "Error: Cannot find $ref_dir/$thinking_file. Continuing without thinking..." >&2
	fi
fi

translate_config

echo "Model file: $model_file"
if [[ -n "$chat_template_file" ]]; then
	echo "chat_template_file: $chat_template_file"
fi
echo "mcp_enabled: $mcp_enabled; mcp_port: $mcp_port"
echo ""

# print mcp config
if [[ -n "$mcp_fp" ]]; then
	echo "mcp config:"
	cat "$mcp_fp"
	echo ""
fi

echo "Config: $config"
echo ""
display_args=()
skip_chat_template=0
for arg in "${config_args[@]}"; do
	if [[ $skip_chat_template -eq 1 ]]; then
		skip_chat_template=0
		continue
	fi
	if [[ "$arg" == "--chat-template" ]]; then
		skip_chat_template=1
		continue
	fi
	display_args[${#display_args[@]}]="$arg"
done
echo "Running: mlx_lm.server --model $model_file ${display_args[*]}"

echo ""

# execute mlx_lm.server and mcp-proxy if specified
if confirm_yes "Confirm [y/N] -> "; then
	echo ""

	if [[ $mcp_enabled -ne 0 && -n "$mcp_fp" ]]; then
		start_mcp_proxy
	fi

	mlx_lm.server --model "$model_file" "${config_args[@]}"
else
	echo -e "\n\nExecution aborted."
fi
