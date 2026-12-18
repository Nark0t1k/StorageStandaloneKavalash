param(
    [Parameter(Mandatory=$true)][string]$PzJar,
    [switch]$Test
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$classes = Join-Path $root 'build\production-classes'
$tests = Join-Path $root 'build\production-tests'
$target = Join-Path $root 'build\dist\KavalashStorageProd.jar'
if (-not (Test-Path $PzJar)) { throw 'projectzomboid.jar introuvable.' }
$version = & javac -version 2>&1
if ($LASTEXITCODE -ne 0 -or $version -notmatch 'javac 25') {
    throw "JDK 25 requis pour B42.21 (detecte: $version)"
}
if (Test-Path $classes) { Remove-Item $classes -Recurse -Force }
New-Item -ItemType Directory -Force $classes | Out-Null
$src = @(
  (Join-Path $root 'prod\src\fr\kavalash\storage\prod\Main.java'),
  (Join-Path $root 'prod\src\fr\kavalash\storage\prod\Bridge.java'),
  (Join-Path $root 'src\main\java\fr\kavalash\storage\r6\R8LiveStore.java'),
  (Join-Path $root 'src\main\java\fr\kavalash\storage\r6\R10CompleteStore.java'),
  (Join-Path $root 'src\main\java\fr\kavalash\storage\v2\StorageDatabase.java'),
  (Join-Path $root 'src\main\java\fr\kavalash\storage\v2\StorageChargeMath.java'),
  (Join-Path $root 'src\main\java\fr\kavalash\storage\v2\NativeItemCodec.java')
)
& javac -encoding UTF-8 -cp $PzJar -d $classes @src
if ($LASTEXITCODE -ne 0) { throw 'Compilation production echouee.' }
if ($Test) {
    if (Test-Path $tests) { Remove-Item $tests -Recurse -Force }
    New-Item -ItemType Directory -Force $tests | Out-Null
    $testRoot = Join-Path $root '..\..\..\..\tests\Kavalash_Storage\java'
    $testSources = @(
       (Join-Path $testRoot 'fr\kavalash\storage\v2\StorageDatabaseSmokeTest.java'),
       (Join-Path $testRoot 'fr\kavalash\storage\v2\StorageAggregationSmokeTest.java'),
       (Join-Path $testRoot 'fr\kavalash\storage\v2\StorageProductionBatchSmokeTest.java'),
       (Join-Path $testRoot 'fr\kavalash\storage\v2\StorageStrictGroupingSmokeTest.java'),
       (Join-Path $testRoot 'fr\kavalash\storage\r6\R14ReliabilitySmokeTest.java')
    )
    & javac -encoding UTF-8 -cp "$classes;$PzJar" -d $tests @testSources
    if ($LASTEXITCODE -ne 0) { throw 'Compilation tests SQLite echouee.' }
    foreach ($smokeTestClass in @('StorageDatabaseSmokeTest','StorageAggregationSmokeTest','StorageProductionBatchSmokeTest','StorageStrictGroupingSmokeTest')) {
        & java -cp "$tests;$classes;$PzJar" ("fr.kavalash.storage.v2." + $smokeTestClass)
        if ($LASTEXITCODE -ne 0) { throw "Test SQL echoue: $smokeTestClass" }
    }
    & java -cp "$tests;$classes;$PzJar" fr.kavalash.storage.r6.R14ReliabilitySmokeTest
    if ($LASTEXITCODE -ne 0) { throw 'Test de concurrence SQL R14 echoue.' }
}
New-Item -ItemType Directory -Force (Split-Path -Parent $target) | Out-Null
& jar --create --file $target -C $classes .
if ($LASTEXITCODE -ne 0) { throw 'Construction JAR echouee.' }
$entries = @(& jar --list --file $target)
if ($entries -notcontains 'fr/kavalash/storage/prod/Main.class' -or
    $entries -notcontains 'fr/kavalash/storage/prod/Bridge.class') {
    throw 'Le JAR ne contient pas les classes ZombieBuddy attendues.'
}
Write-Host "JAR production cree : $target"
Write-Host ("SHA256: " + (Get-FileHash -Algorithm SHA256 $target).Hash)
Write-Warning 'Copier le JAR valide dans le dossier java/ prive du serveur ; ne pas publier ce JAR dans le Workshop.'
