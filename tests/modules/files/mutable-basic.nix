{
  home.file."mutable-file" = {
    text = "mutable content\n";
    mutable = true;
  };

  home.file."linked-file".text = "linked content\n";

  nmt.script = ''
    assertPathNotExists home-files/mutable-file
    assertFileExists home-files/linked-file

    assertFileExists home-mutable-files/mutable-file
    assertFileContent home-mutable-files/.metadata \
      ${builtins.toFile "expected-metadata" "mutable-file\tinherit\n"}
  '';
}
