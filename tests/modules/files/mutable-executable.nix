{
  home.file."mutable-exec" = {
    text = "#!/bin/sh\necho hi\n";
    executable = true;
    mutable = true;
  };

  nmt.script = ''
    assertFileExists home-mutable-files/mutable-exec
    assertFileContent home-mutable-files/.metadata \
      ${builtins.toFile "expected-metadata" "mutable-exec\ttrue\n"}
  '';
}
