import Foundation

nonisolated enum ShellCompletion {
    static let bashScript = #"""
    _swipterm() {
        local IFS=$'\n'
        local args=()
        local i
        for ((i = 1; i <= COMP_CWORD; i++)); do
            args+=("${COMP_WORDS[i]-}")
        done
        if [[ "${COMP_WORDS[COMP_CWORD]-}" == "=" ]]; then
            args[${#args[@]}-1]=""
        elif [[ $COMP_CWORD -ge 2 && "${COMP_WORDS[COMP_CWORD-1]-}" == "=" ]]; then
            unset 'args[${#args[@]}-2]'
        fi
        COMPREPLY=($(swipterm __complete -- "${args[@]}" 2>/dev/null))
    }
    complete -F _swipterm swipterm
    """# + "\n"

    private static let bashProfileHook = #"""
    if [ -n "${BASH_VERSION:-}" ]; then
        case $- in
        *i*) [ -r /usr/share/bash-completion/completions/swipterm ] && . /usr/share/bash-completion/completions/swipterm ;;
        esac
    fi
    """# + "\n"

    private static let macOSBashHook =
        "[ -r /usr/local/share/bash-completion/completions/swipterm ] && . /usr/local/share/bash-completion/completions/swipterm"

    static let zshScript: String = {
        let completeArchive = ContainerPlatform.macOSSupport != nil ? #"""
            if [[ "$words[2]" == xcode && "$words[3]" == install && "$words[CURRENT-1]" == --file ]]; then
                _files -g '*.[xX][iI][pP]'
                return
            fi
            if [[ "$words[2]" == device && ( ( "$words[3]" == import && CURRENT -eq 4 ) || ( "$words[3]" == export && CURRENT -eq 5 ) ) ]]; then
                _files
                return
            fi
        """# : ""
        return #"""
        #compdef swipterm

        _swipterm() {
        \#(completeArchive)
            local -a completions
            local line val desc
            for line in "${(@f)$(swipterm __complete --descriptions -- "${(@)words[2,CURRENT]}" 2>/dev/null)}"; do
                [[ -n "$line" ]] || continue
                val="${line%%$'\t'*}"
                desc="${line#*$'\t'}"
                val="${val//:/\\:}"
                if [[ "$line" == *$'\t'* && -n "$desc" ]]; then
                    completions+=("${val}:${desc}")
                else
                    completions+=("$val")
                fi
            done
            _describe 'swipterm' completions
        }

        if [[ "$funcstack[1]" == "_swipterm" ]]; then
            _swipterm "$@"
        else
            compdef _swipterm swipterm
        fi
        """# + "\n"
    }()

    static func zshScript(for _: ContainerPlatform) -> String {
        zshScript
    }

    private static let zshLoginHook = "[[ -o interactive ]] && (( ! $+functions[compdef] )) && autoload -Uz compinit && compinit -C"

    static let fishScript = #"""
    function __swipterm_complete
        set -l tokens (commandline -opc)
        set -l current (commandline -ct)
        set -e tokens[1]
        swipterm __complete --descriptions -- $tokens "$current" 2>/dev/null
    end

    complete -c swipterm -f -a '(__swipterm_complete)'
    """# + "\n"

    static let nushellScript = #"""
    def "nu-complete swipterm" [context: string] {
        let trimmed = ($context | str trim)
        let parts = if ($trimmed | is-empty) { [] } else { $trimmed | split row -r '\s+' | skip 1 }
        let args = if ($context =~ '\s$') { $parts | append "" } else { $parts }
        ^swipterm __complete --descriptions -- ...$args
        | lines
        | where ($it | is-not-empty)
        | each {|line|
            $line | split column "\t" value description | first
        }
    }

    export extern swipterm [
        ...args: string@"nu-complete swipterm"
    ]
    """# + "\n"

    static func install(on fileSystem: any GuestFileSystem, platform: ContainerPlatform) async throws {
        let zshFile = (
            "/usr/local/share/zsh/site-functions",
            "/usr/local/share/zsh/site-functions/_swipterm",
            zshScript
        )
        let files: [(directory: String, path: String, contents: String)] = switch platform {
        case .linux:
            [
                ("/usr/share/bash-completion/completions", "/usr/share/bash-completion/completions/swipterm", bashScript),
                ("/etc/profile.d", "/etc/profile.d/zz-swipterm-completion.sh", bashProfileHook),
                zshFile,
                ("/etc/fish/completions", "/etc/fish/completions/swipterm.fish", fishScript),
                ("/usr/share/nushell/vendor/autoload", "/usr/share/nushell/vendor/autoload/swipterm.nu", nushellScript),
            ]
        case .macOS:
            [
                ("/usr/local/share/bash-completion/completions", "/usr/local/share/bash-completion/completions/swipterm", bashScript),
                zshFile,
                ("\(MacOSSoftware.homebrewPrefix)/share/fish/vendor_completions.d", "\(MacOSSoftware.homebrewPrefix)/share/fish/vendor_completions.d/swipterm.fish", fishScript),
                ("/Library/Application Support/nushell/vendor/autoload", "/Library/Application Support/nushell/vendor/autoload/swipterm.nu", nushellScript),
            ]
        }
        for file in files {
            try await fileSystem.createDirectory(file.directory, withIntermediateDirectories: true)
            // ALT's /etc/profile only sources executable files from /etc/profile.d.
            try await fileSystem.writeFile(file.path, contents: Data(file.contents.utf8), permissions: file.directory == "/etc/profile.d" ? 0o755 : 0o644)
        }
        if platform == .macOS {
            try await fileSystem.appendLineIfMissing(macOSBashHook, to: "/etc/bashrc")
        }
        let zloginPath: String
        if try await fileSystem.fileType(at: "/etc/zsh") == .directory {
            zloginPath = "/etc/zsh/zlogin"
        } else if try await [fileSystem.fileType(at: "/bin/zsh"), fileSystem.fileType(at: "/usr/bin/zsh")].contains(where: { $0 != nil }) {
            zloginPath = "/etc/zlogin"
        } else {
            return
        }
        try await fileSystem.appendLineIfMissing(zshLoginHook, to: zloginPath)
    }
}
