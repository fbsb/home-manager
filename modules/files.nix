{
  pkgs,
  config,
  lib,
  ...
}:

let

  # The effective per-file mutable flag: explicit value wins, otherwise the
  # global default applies.
  isMutable = f: if f.mutable != null then f.mutable else config.home.mutableFiles;

  cfg =
    let
      allFiles = lib.attrValues config.home.file;
      enabledFiles = lib.filter (f: f.enable) allFiles;

      # We sort to ascending target path length. This ensures that a directory
      # end up earlier in the list so that we can more easily detect when
      # another file is placed inside this directory.
      #
      # Specifically, we want to detect two cases:
      #
      # - A directory is symlinked to the target, attempting to place a file
      #   inside this directory is an error since it would entail modifying the
      #   source directory.
      #
      # - A directory is recursively symlinked to the target, attempting to
      #   place a file inside this directory is allowed. If the placed file
      #   overlaps with a path from the recursively symlinked directory it will
      #   override the one from the directory.
      sortedFiles = lib.lists.sortOn (f: lib.stringLength f.target) enabledFiles;
    in
    sortedFiles;

  linkCfg = lib.filter (f: !isMutable f) cfg;
  mutableCfg = lib.filter isMutable cfg;

  inherit (config.home) fileOverlapResolution homeDirectory;

  inherit
    (
      (import ./lib/file-type.nix {
        inherit homeDirectory lib pkgs;
      })
    )
    fileType
    ;

  sourceStorePath =
    file:
    let
      sourcePath = toString file.source;
      sourceName = config.lib.strings.storeFileName (baseNameOf sourcePath);
    in
    if builtins.hasContext sourcePath then
      file.source
    else
      builtins.path {
        path = file.source;
        name = sourceName;
      };

  putterStatePath = "${config.xdg.stateHome}/home-manager/putter-state.json";

in

{
  options = {
    home.file = lib.mkOption {
      description = "Attribute set of files to link into the user home.";
      default = { };
      type = fileType "home.file" "{env}`HOME`" homeDirectory;
    };

    home.mutableFiles = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Default value of [](#opt-home.file._name_.mutable) for any
        `home.file` entry (including those declared through `xdg.configFile`,
        `xdg.dataFile`, etc.) that does not set it explicitly.

        When `true`, files are *copied* into place rather than symlinked from
        the Nix store, so they can be modified at runtime. The copies are
        overwritten on every Home Manager activation, so user edits are not
        preserved.
      '';
    };

    home.mutableFilesCopyCommand = lib.mkOption {
      type = lib.types.enum [
        "cp"
        "rsync"
      ];
      default = "cp";
      description = ''
        Tool used to copy mutable files (see [](#opt-home.mutableFiles)) into
        place during activation. `cp` uses `coreutils` (always available);
        `rsync` is available when {var}`pkgs.rsync` is installed and may be
        faster for large directory trees as it skips unchanged files.
      '';
    };

    home.fileOverlapResolution = lib.mkOption {
      type = lib.types.enum [
        "ignore"
        "error"
        "override"
      ];
      default = "ignore";
      visible = false;
      description = ''
        Determines how to handle a conflict between a file occurring due to
        recursive symlinking and regular symlinking.

        The default, "ignore", is the one most closely matching the legacy
        behavior. It keeps the recursively linked file and ignores the regularly
        symlinked one. The "error" alternative causes the `file-files` build to
        error out. The "override" alternative replaces the recursively linked
        file by the regularly linked one.

        This option should be considered experimental and is therefore hidden
        from documentation at this time.
      '';
    };

    home.fileActivator = lib.mkOption {
      type =
        with lib.types;
        enum [
          "legacy"
          "putter"
        ];
      default = "legacy";
      example = "putter";
      visible = false;
      description = ''
        The tooling to use to place files during activation.

        The legacy option (currently the default) is the built-in tooling that
        is very robust, but is limited in future potential.

        The putter option is a new external tool that may replace the legacy
        alternative in the future. It is not as hardened as the legacy
        alternative but will allow future features such as file copying.

        This option should be considered experimental and is therefore hidden
        from documentation at this time.
      '';
    };

    home-files = lib.mkOption {
      type = lib.types.package;
      internal = true;
      description = "Package to contain all home files";
    };

    home.internal = {
      filePutterConfig = lib.mkOption {
        type = lib.types.package;
        internal = true;
        description = "Putter configuration.";
      };
    };

    home-mutable-files = lib.mkOption {
      type = lib.types.package;
      internal = true;
      description = ''
        Package containing the "manifest" tree for mutable files. Each entry
        in this tree mirrors the location it will be copied to in `$HOME`, and
        is itself a symlink pointing to the canonical source path (a file or
        directory in the Nix store). A sidecar `.metadata` file at the root
        lists the executable flag for each entry.
      '';
    };
  };

  config = {
    assertions = [
      (
        let
          dups = lib.attrNames (
            lib.filterAttrs (_n: v: v > 1) (
              lib.foldAttrs (acc: v: acc + v) 0 (map (v: { ${v.target} = 1; }) cfg)
            )
          );
          dupsStr = lib.concatStringsSep ", " dups;
        in
        {
          assertion = dups == [ ];
          message = ''
            Conflicting managed target files: ${dupsStr}

            This may happen, for example, if you have a configuration similar to

                home.file = {
                  conflict1 = { source = ./foo.nix; target = "baz"; };
                  conflict2 = { source = ./bar.nix; target = "baz"; };
                }'';
        }
      )
    ];

    #  Using this function it is possible to make `home.file` create a
    #  symlink to a path outside the Nix store. For example, a Home Manager
    #  configuration containing
    #
    #      `home.file."foo".source = config.lib.file.mkOutOfStoreSymlink ./bar;`
    #
    #  would upon activation create a symlink `~/foo` that points to the
    #  absolute path of the `bar` file relative the configuration file.
    lib.file.mkOutOfStoreSymlink =
      path:
      let
        pathStr = toString path;
        name = lib.hm.strings.storeFileName (baseNameOf pathStr);
      in
      pkgs.runCommandLocal name { } "ln -s ${lib.escapeShellArg pathStr} $out";

    # This verifies that the links we are about to create will not
    # overwrite an existing file.
    home.activation.checkLinkTargets = lib.hm.dag.entryBefore [ "writeBoundary" ] (
      let
        # Paths that should be forcibly overwritten by Home Manager.
        # Caveat emptor!
        forcedPaths = lib.concatMapStringsSep " " (p: ''"$HOME"/${lib.escapeShellArg p}'') (
          map (v: v.target) (lib.filter (v: v.force) cfg)
        );

        storeDir = lib.escapeShellArg builtins.storeDir;

        legacyCheckScript = pkgs.replaceVars ./files/check-link-targets.sh {
          inherit (config.lib.bash) initHomeManagerLib;
          inherit forcedPaths storeDir;
        };

        legacyCheckLinkTargets = ''
          function checkNewGenCollision() {
            local newGenFiles
            newGenFiles="$(readlink -e "$newGenPath/home-files")"
            find "$newGenFiles" \( -type f -or -type l \) \
                -exec bash ${legacyCheckScript} "$newGenFiles" {} +
          }

          checkNewGenCollision || exit 1
        '';

        # If Putter is not enabled, then generate a fake state file to allow
        # switching to Putter in the future.
        putterCompatState =
          let
            putter = import ./lib/putter.nix { inherit lib; };
            manifest = putter.mkPutterCompatState {
              sourceBaseDirectory = config.home-files;
              targetBaseDirectory = config.home.homeDirectory;
              fileEntries = linkCfg;
            };
          in
          pkgs.writeText "hm-putter-state.json" manifest;

        putterCheckLinkTargets = ''
          # If no Putter state file exists already, then we assume that we are
          # moving from a legacy file placement setup to a Putter one. We
          # therefore copy in a Putter compatible state file to avoid conflict
          # errors from Putter.
          if [[ ! -f ${lib.escapeShellArg putterStatePath} ]]; then
            run install -Dp -m600 $VERBOSE_ARG ${
              lib.escapeShellArgs [
                putterCompatState
                putterStatePath
              ]
            }
          fi

          ${lib.getExe pkgs.putter} check $VERBOSE_ARG \
            --state-file ${lib.escapeShellArg putterStatePath} \
            ${config.home.internal.filePutterConfig}
        '';
      in
      if config.home.fileActivator == "putter" then putterCheckLinkTargets else legacyCheckLinkTargets
    );

    # This activation script will
    #
    # 1. Remove files from the old generation that are not in the new
    #    generation.
    #
    # 2. Symlink files from the new generation into $HOME.
    #
    # This order is needed to ensure that we always know which links
    # belong to which generation. Specifically, if we're moving from
    # generation A to generation B having sets of home file links FA
    # and FB, respectively then cleaning before linking produces state
    # transitions similar to
    #
    #      FA   →   FA ∩ FB   →   (FA ∩ FB) ∪ FB = FB
    #
    # and a failure during the intermediate state FA ∩ FB will not
    # result in lost links because this set of links are in both the
    # source and target generation.
    home.activation.linkGeneration = lib.hm.dag.entryAfter [ "writeBoundary" ] (
      let
        storeDir = lib.escapeShellArg builtins.storeDir;

        copyCmd = config.home.mutableFilesCopyCommand;
        rsyncBin = "${pkgs.rsync}/bin/rsync";

        legacyLink = pkgs.writeShellScript "link" ''
          ${config.lib.bash.initHomeManagerLib}

          newGenFiles="$1"
          shift

          # Classify every target using bash builtins only: even one forked
          # process per file costs several milliseconds on some platforms
          # (notably darwin), which dominates activation time when a profile
          # carries hundreds of links. Targets occupied by a regular file or
          # directory keep the original per-file handling (backup and
          # identical-content skip) on the slow path below.
          declare -a symlinkTargets=() symlinkSources=()
          declare -a linkSources=() linkDirs=()
          declare -a slowSources=()
          for sourcePath in "$@" ; do
            relativePath="''${sourcePath#$newGenFiles/}"
            targetPath="$HOME/$relativePath"
            if [[ -L "''${targetPath%/*}" ]] ; then
              # The parent directory is itself a symlink (e.g. a stale
              # whole-directory link from an older layout). The batched
              # `ln -n -t` below would refuse it ("Not a directory"), while
              # the original per-file `ln -T` traverses it; keep upstream
              # behavior on the slow path.
              slowSources+=("$sourcePath")
            elif [[ -L "$targetPath" ]] ; then
              symlinkTargets+=("$targetPath")
              symlinkSources+=("$sourcePath")
            elif [[ -e "$targetPath" ]] ; then
              slowSources+=("$sourcePath")
            else
              linkSources+=("$sourcePath")
              linkDirs+=("''${targetPath%/*}")
            fi
          done

          # Resolve all existing symlinks with a single readlink call and
          # relink only those not already pointing at the new generation.
          if [[ ''${#symlinkTargets[@]} -gt 0 ]] ; then
            i=0
            while IFS= read -r -d "" currentSource ; do
              if [[ "$currentSource" != "''${symlinkSources[i]}" ]] ; then
                linkSources+=("''${symlinkSources[i]}")
                linkDirs+=("''${symlinkTargets[i]%/*}")
              fi
              i=$(( i + 1 ))
            done < <(readlink -z -- "''${symlinkTargets[@]}")

            # readlink prints no record for an operand that vanished since
            # the classification loop above, and its exit status is lost
            # through the process substitution. A missing record shifts
            # every later result onto the wrong source, so the links after
            # it would be compared against someone else's target and left
            # stale. The record count is the only signal that happened.
            if [[ $i -ne ''${#symlinkTargets[@]} ]] ; then
              errorEcho "A link target changed while resolving symlinks; retry activation."
              exit 1
            fi
          fi

          # Create all missing parent directories in one mkdir call.
          declare -A missingDirs=()
          for targetDir in "''${linkDirs[@]}" ; do
            [[ -d "$targetDir" ]] || missingDirs[$targetDir]=1
          done
          if [[ ''${#missingDirs[@]} -gt 0 ]] ; then
            run mkdir -p $VERBOSE_ARG -- "''${!missingDirs[@]}" || exit 1
          fi

          # Group the pending links by parent directory, one ln call per
          # directory. The link name always equals the source basename, and
          # -f -n together replace a stale symlink even when it points at a
          # directory (the case -T guarded against in the per-file version;
          # a regular directory in the way takes the slow path instead and
          # fails there just like it always did).
          declare -A dirBatches=()
          for i in "''${!linkSources[@]}" ; do
            dirBatches[''${linkDirs[i]}]+="$i "
          done
          for targetDir in "''${!dirBatches[@]}" ; do
            batch=()
            for i in ''${dirBatches[$targetDir]} ; do
              batch+=("''${linkSources[i]}")
            done
            run ln -sfn $VERBOSE_ARG -t "$targetDir" -- "''${batch[@]}" || exit 1
          done

          # Slow path: the target exists and is not a symlink. This is the
          # original per-file logic, kept verbatim for the rare collisions.
          for sourcePath in "''${slowSources[@]}" ; do
            relativePath="''${sourcePath#$newGenFiles/}"
            targetPath="$HOME/$relativePath"
            if [[ -e "$targetPath" && ! -L "$targetPath" ]] ; then
              if [[ -n "$HOME_MANAGER_BACKUP_COMMAND" ]] ; then
                verboseEcho "Running '$HOME_MANAGER_BACKUP_COMMAND' on '$targetPath'."
                run $HOME_MANAGER_BACKUP_COMMAND "$targetPath" || errorEcho "Running '$HOME_MANAGER_BACKUP_COMMAND' on '$targetPath' failed."
              elif [[ -n "$HOME_MANAGER_BACKUP_EXT" ]] ; then
                # The target exists, back it up
                backup="$targetPath.$HOME_MANAGER_BACKUP_EXT"
                if [[ -e "$backup" && -n "$HOME_MANAGER_BACKUP_OVERWRITE" ]]; then
                  run rm $VERBOSE_ARG "$backup"
                fi
                run mv $VERBOSE_ARG "$targetPath" "$backup" || errorEcho "Moving '$targetPath' failed!"
              fi
            fi

            if [[ -e "$targetPath" && ! -L "$targetPath" ]] && cmp -s "$sourcePath" "$targetPath" ; then
              # The target exists but is identical - don't do anything.
              verboseEcho "Skipping '$targetPath' as it is identical to '$sourcePath'"
            else
              # Place that symlink, --force
              # This can still fail if the target is a directory, in which case we bail out.
              run mkdir -p $VERBOSE_ARG "$(dirname "$targetPath")"
              run ln -Tsf $VERBOSE_ARG "$sourcePath" "$targetPath" || exit 1
            fi
          done
        '';

        copyMutable = pkgs.writeShellScript "copy-mutable" ''
          ${config.lib.bash.initHomeManagerLib}

          mutableManifest="$1"
          metadataFile="$mutableManifest/.metadata"

          [[ -e "$metadataFile" ]] || exit 0

          while IFS=$'\t' read -r relativePath executable ; do
            [[ -n "$relativePath" ]] || continue

            source="$(readlink -e "$mutableManifest/$relativePath")"
            targetPath="$HOME/$relativePath"

            run mkdir -p $VERBOSE_ARG "$(dirname "$targetPath")"

            # Always reset: remove any prior contents at the target.
            if [[ -e "$targetPath" || -L "$targetPath" ]] ; then
              run rm -rf $VERBOSE_ARG "$targetPath"
            fi

            if [[ -d "$source" ]] ; then
              ${
                if copyCmd == "rsync" then
                  ''
                    run mkdir -p $VERBOSE_ARG "$targetPath"
                    run ${rsyncBin} -a --no-perms --chmod=Du+rwx,Fu+rw \
                      "$source/" "$targetPath/" || exit 1
                  ''
                else
                  ''
                    run cp -RT --no-preserve=mode "$source" "$targetPath" || exit 1
                    run chmod -R u+w "$targetPath"
                  ''
              }
            else
              ${
                if copyCmd == "rsync" then
                  ''
                    run ${rsyncBin} -a --no-perms --chmod=u+rw \
                      "$source" "$targetPath" || exit 1
                  ''
                else
                  ''
                    run cp --no-preserve=mode "$source" "$targetPath" || exit 1
                    run chmod u+w "$targetPath"
                  ''
              }

              if [[ "$executable" == "true" ]] ; then
                run chmod +x "$targetPath"
              elif [[ "$executable" == "false" ]] ; then
                run chmod -x "$targetPath"
              fi
            fi
          done < "$metadataFile"
        '';

        legacyCleanup = pkgs.writeShellScript "cleanup" ''
          ${config.lib.bash.initHomeManagerLib}

          # A symbolic link whose target path matches this pattern will be
          # considered part of a Home Manager generation.
          homeFilePattern="$(readlink -e ${storeDir})/*-home-manager-files/*"

          newGenFiles="$1"
          newMutableManifest="$2"
          shift 2
          for relativePath in "$@" ; do
            targetPath="$HOME/$relativePath"
            if [[ -e "$newGenFiles/$relativePath" ]] ; then
              verboseEcho "Checking $targetPath: exists"
            elif [[ -n "$newMutableManifest" && -L "$newMutableManifest/$relativePath" ]] ; then
              # Path moved from link-based to mutable in the new generation.
              # The mutable copy step will recreate it; just drop the old link.
              verboseEcho "Checking $targetPath: now mutable (deleting old link)"
              if [[ -L "$targetPath" && "$(readlink "$targetPath")" == $homeFilePattern ]] ; then
                run rm $VERBOSE_ARG "$targetPath"
              fi
            elif [[ ! "$(readlink "$targetPath")" == $homeFilePattern ]] ; then
              warnEcho "Path '$targetPath' does not link into a Home Manager generation. Skipping delete."
            else
              verboseEcho "Checking $targetPath: gone (deleting)"
              run rm $VERBOSE_ARG "$targetPath"

              # Recursively delete empty parent directories.
              targetDir="$(dirname "$relativePath")"
              if [[ "$targetDir" != "." ]] ; then
                pushd "$HOME" > /dev/null

                # Call rmdir with a relative path excluding $HOME.
                # Otherwise, it might try to delete $HOME and exit
                # with a permission error.
                run rmdir $VERBOSE_ARG \
                    -p --ignore-fail-on-non-empty \
                    "$targetDir"

                popd > /dev/null
              fi
            fi
          done
        '';

        cleanupMutable = pkgs.writeShellScript "cleanup-mutable" ''
          ${config.lib.bash.initHomeManagerLib}

          oldMutableManifest="$1"
          newGenFiles="$2"
          newMutableManifest="$3"
          oldMetadata="$oldMutableManifest/.metadata"

          [[ -e "$oldMetadata" ]] || exit 0

          while IFS=$'\t' read -r relativePath _executable ; do
            [[ -n "$relativePath" ]] || continue
            targetPath="$HOME/$relativePath"

            # If the path still exists in either the new link tree or the new
            # mutable manifest, keep it: the link/copy step will refresh it.
            if [[ -e "$newGenFiles/$relativePath" ]] ; then
              verboseEcho "Checking mutable $targetPath: now linked"
              continue
            fi
            if [[ -n "$newMutableManifest" && -L "$newMutableManifest/$relativePath" ]] ; then
              verboseEcho "Checking mutable $targetPath: still mutable"
              continue
            fi

            verboseEcho "Checking mutable $targetPath: gone (deleting)"
            if [[ -e "$targetPath" || -L "$targetPath" ]] ; then
              run rm -rf $VERBOSE_ARG "$targetPath"
            fi

            targetDir="$(dirname "$relativePath")"
            if [[ "$targetDir" != "." ]] ; then
              pushd "$HOME" > /dev/null
              run rmdir $VERBOSE_ARG \
                  -p --ignore-fail-on-non-empty \
                  "$targetDir" 2>/dev/null || true
              popd > /dev/null
            fi
          done < "$oldMetadata"
        '';

        linkFiles =
          if config.home.fileActivator == "putter" then
            ''
              ${lib.getExe pkgs.putter} apply $VERBOSE_ARG ''${DRY_RUN:+--dry-run} \
                --state-file ${lib.escapeShellArg putterStatePath} \
                ${config.home.internal.filePutterConfig}
            ''
          else
            ''
              local newGenFiles
              newGenFiles="$(readlink -e "$newGenPath/home-files")"
              find "$newGenFiles" \( -type f -or -type l \) \
                -exec bash ${legacyLink} "$newGenFiles" {} +
            '';
      in
      ''
        function linkNewGen() {
          _i "Creating home file links in %s" "$HOME"
          ${linkFiles}
        }

        function copyMutableNewGen() {
          local newMutableManifest=""
          if [[ -e "$newGenPath/home-mutable-files" ]] ; then
            newMutableManifest="$(readlink -e "$newGenPath/home-mutable-files")"
          fi
          if [[ -z "$newMutableManifest" || ! -e "$newMutableManifest/.metadata" ]] ; then
            return
          fi

          _i "Copying mutable files into %s" "$HOME"
          bash ${copyMutable} "$newMutableManifest"
        }

        function cleanOldGen() {
          if [[ ! -v oldGenPath || ! -e "$oldGenPath/home-files" ]] ; then
            return
          fi

          _i "Cleaning up orphan links from %s" "$HOME"

          local newGenFiles oldGenFiles newMutableManifest
          newGenFiles="$(readlink -e "$newGenPath/home-files")"
          oldGenFiles="$(readlink -e "$oldGenPath/home-files")"
          newMutableManifest=""
          if [[ -e "$newGenPath/home-mutable-files" ]] ; then
            newMutableManifest="$(readlink -e "$newGenPath/home-mutable-files")"
          fi

          # Apply the cleanup script on each leaf in the old
          # generation. The find command below will print the
          # relative path of the entry.
          ${lib.optionalString (config.home.fileActivator == "legacy") ''
            find "$oldGenFiles" '(' -type f -or -type l ')' -printf '%P\0' \
              | xargs -0 bash ${legacyCleanup} "$newGenFiles" "$newMutableManifest"
          ''}
        }

        function cleanOldMutable() {
          if [[ ! -v oldGenPath || ! -e "$oldGenPath/home-mutable-files" ]] ; then
            return
          fi

          _i "Cleaning up orphan mutable files from %s" "$HOME"

          local oldMutableManifest newGenFiles newMutableManifest
          oldMutableManifest="$(readlink -e "$oldGenPath/home-mutable-files")"
          newGenFiles="$(readlink -e "$newGenPath/home-files")"
          newMutableManifest=""
          if [[ -e "$newGenPath/home-mutable-files" ]] ; then
            newMutableManifest="$(readlink -e "$newGenPath/home-mutable-files")"
          fi

          bash ${cleanupMutable} \
            "$oldMutableManifest" "$newGenFiles" "$newMutableManifest"
        }

        cleanOldGen
        cleanOldMutable
        linkNewGen
        copyMutableNewGen
      ''
    );

    home.activation.checkFilesChanged = lib.hm.dag.entryBefore [ "linkGeneration" ] (
      let
        homeDirArg = lib.escapeShellArg homeDirectory;
      in
      ''
        function _cmp() {
          if [[ -d $1 && -d $2 ]]; then
            diff -rq "$1" "$2" &> /dev/null
          else
            cmp --quiet "$1" "$2"
          fi
        }
        declare -A changedFiles
      ''
      + lib.concatMapStrings (
        v:
        let
          targetArg = lib.escapeShellArg v.target;
        in
        if isMutable v then
          # Mutable files are always overwritten on activation, so always
          # consider them changed and fire the onChange hook unconditionally.
          ''
            changedFiles[${targetArg}]=1
          ''
        else
          let
            sourceArg = lib.escapeShellArg (sourceStorePath v);
          in
          ''
            _cmp ${sourceArg} ${homeDirArg}/${targetArg} \
              && changedFiles[${targetArg}]=0 \
              || changedFiles[${targetArg}]=1
          ''
      ) (lib.filter (v: v.onChange != "") cfg)
      + ''
        unset -f _cmp
      ''
    );

    home.activation.onFilesChange = lib.hm.dag.entryAfter [ "linkGeneration" ] (
      lib.concatMapStrings (v: ''
        if (( ''${changedFiles[${lib.escapeShellArg v.target}]} == 1 )); then
          if [[ -v DRY_RUN || -v VERBOSE ]]; then
            echo "Running onChange hook for" ${lib.escapeShellArg v.target}
          fi
          if [[ ! -v DRY_RUN ]]; then
            ${v.onChange}
          fi
        fi
      '') (lib.filter (v: v.onChange != "") cfg)
    );

    home.internal.filePutterConfig =
      let
        putter = import ./lib/putter.nix { inherit lib; };
        manifest = putter.mkPutterManifest {
          inherit putterStatePath;
          sourceBaseDirectory = config.home-files;
          targetBaseDirectory = config.home.homeDirectory;
          fileEntries = linkCfg;
        };
      in
      pkgs.writeText "hm-putter.json" manifest;

    # Symlink directories and files that have the right execute bit.
    # Copy files that need their execute bit changed.
    home-files =
      pkgs.runCommandLocal "home-manager-files"
        {
          nativeBuildInputs = [ pkgs.lndir ];
        }
        (
          ''
            mkdir -p $out

            # Needed in case /nix is a symbolic link.
            realOut="$(realpath -m "$out")"

            # An associative array of previously handled target paths. This is
            # the path handled for the declared file in home.file. That is, if a
            # file has been specified as recursive, then this array will only
            # contain the recursion root, not the visited files.
            declare -A seenTargets

            function setExecutableBit() {
              local target="$1"
              local executable="$2"

              if [[ $executable == inherit ]]; then
                # Don't change file mode if it should match the source.
                :
              elif [[ $executable ]]; then
                chmod +x "$target"
              else
                chmod -x "$target"
              fi
            }

            function insertFileEntry() {
              local source="$1"
              local target="$2"
              local executable="$3"
              local isExecutable

              [[ -x $source ]] && isExecutable=1 || isExecutable=""

              # Link the file into the home file directory if possible,
              # i.e., if the executable bit of the source is the same we
              # expect for the target. Otherwise, we copy the file and
              # set the executable bit to the expected value.
              if [[ $executable == inherit || $isExecutable == $executable ]]; then
                ln -s "$source" "$target"
              else
                cp "$source" "$target"
                setExecutableBit "$target" "$executable"
              fi
            }

            function setLinkedFileExecutableBit() {
              local target="$1"
              local executable="$2"
              local isExecutable

              if [[ -d $target || ! -e $target ]]; then
                return
              fi

              [[ -x $target ]] && isExecutable=1 || isExecutable=""

              if [[ $executable == inherit || $isExecutable == $executable ]]; then
                return
              fi

              local tmp
              tmp="$(mktemp "$target.XXXXXX")"

              cp "$target" "$tmp"
              setExecutableBit "$tmp" "$executable"
              mv -f "$tmp" "$target"
            }

            function insertFile() {
              local source="$1"
              local relTarget="$2"
              local executable="$3"
              local recursive="$4"
              local ignorelinks="$5"

              # If the target has already been seen then we have a collision. Note, this
              # should not happen due to the assertion found in the 'files' module.
              # We therefore simply log the conflict and otherwise ignore it,
              # mainly to make the `files-target-conflict` test work as expected.
              if [[ ''${seenTargets["$relTarget"]} ]]; then
                echo "File conflict for file '$relTarget'" >&2
                return
              fi

              # If the path already exists as a non-directory, then we are
              # conflicting with a file from a recursively linked directory. Log
              # this fact and error out the build.
              if [[ -e "$realOut/$relTarget" && ! -d "$realOut/$relTarget" ]]; then
                echo "$relTarget conflicts with recursively symlinked file" >&2
                ${
                  if fileOverlapResolution == "ignore" then
                    "return"
                  else if fileOverlapResolution == "error" then
                    "exit 1"
                  else if fileOverlapResolution == "override" then
                    ''rm "$realOut/$relTarget"''
                  else
                    abort ''Unknown file resolution overlap "${fileOverlapResolution}"''
                }
              fi

              # Record that we have seen this target file.
              seenTargets["$relTarget"]=1

              # Figure out the real absolute path to the target.
              local target
              target="$(realpath -m "$realOut/$relTarget")"

              # Target path must be within $HOME.
              if [[ ! $target == $realOut* ]] ; then
                echo "Error installing file '$relTarget' outside \$HOME" >&2
                exit 1
              fi

              mkdir -p "$(dirname "$target")"
              if [[ -d $source ]]; then
                if [[ $recursive ]]; then
                  mkdir -p "$target"
                  if [[ $ignorelinks ]]; then
                    lndir -silent -ignorelinks "$source" "$target"
                  else
                    lndir -silent "$source" "$target"
                  fi

                  if [[ $executable != inherit ]]; then
                    local linkedFile

                    while IFS= read -r -d "" linkedFile; do
                      setLinkedFileExecutableBit "$linkedFile" "$executable"
                    done < <(find "$target" \( -type f -or -type l \) -print0)
                  fi
                else
                  ln -s "$source" "$target"
                fi
              else
                insertFileEntry "$source" "$target" "$executable"
              fi
            }
          ''
          + lib.concatStrings (
            map (v: ''
              insertFile ${
                lib.escapeShellArgs [
                  (sourceStorePath v)
                  v.target
                  (if v.executable == null then "inherit" else toString v.executable)
                  (toString v.recursive)
                  (toString v.ignorelinks)
                ]
              }
            '') linkCfg
          )
        );

    # The mutable-files "manifest" tree: each declared mutable entry is a
    # symbolic link at its target relative path inside `$out`, pointing to the
    # canonical source (file or directory) in the Nix store. The sidecar
    # `.metadata` file at the root records the executable flag per entry, used
    # by the activation copy script.
    home-mutable-files = pkgs.runCommandLocal "home-manager-mutable-files" { } (
      ''
        mkdir -p $out
        touch $out/.metadata

        insertMutable() {
          local source="$1"
          local relTarget="$2"
          local executable="$3"

          mkdir -p "$out/$(dirname "$relTarget")"
          ln -s "$source" "$out/$relTarget"
          printf '%s\t%s\n' "$relTarget" "$executable" >> $out/.metadata
        }
      ''
      + lib.concatStrings (
        map (v: ''
          insertMutable ${
            lib.escapeShellArgs [
              (sourceStorePath v)
              v.target
              (if v.executable == null then "inherit" else toString v.executable)
            ]
          }
        '') mutableCfg
      )
    );
  };
}
