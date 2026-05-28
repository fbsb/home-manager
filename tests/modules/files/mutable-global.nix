{
  home.mutableFiles = true;

  home.file."mutable-by-default".text = "x\n";
  home.file."explicit-linked" = {
    text = "y\n";
    mutable = false;
  };

  nmt.script = ''
    # Global default makes this entry mutable.
    assertPathNotExists home-files/mutable-by-default
    assertFileExists home-mutable-files/mutable-by-default

    # Per-file mutable=false overrides the global default.
    assertFileExists home-files/explicit-linked
    assertPathNotExists home-mutable-files/explicit-linked

    assertFileContent home-mutable-files/.metadata \
      ${builtins.toFile "expected-metadata" "mutable-by-default\tinherit\n"}
  '';
}
