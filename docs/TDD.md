# 测试 · Testing · 테스트 · テスト

[简体中文](#zh) · [English](#en) · [한국어](#ko) · [日本語](#ja)

<a id="zh"></a>

## 简体中文

仅在一次性隔离环境运行测试。部分用例会写入 `/data/adb` 和 `/vendor`。先复现失败，再修复并运行快测。发布前运行完整测试，记录未覆盖的设备场景。

<a id="en"></a>

## English

Use a disposable test environment. Some tests write to `/data/adb` and `/vendor`. Reproduce the failure, fix it, then run quick checks. Run the full suite before publishing and document untested device scenarios.

<a id="ko"></a>

## 한국어

일회용 격리 환경에서만 실행하세요. 일부 테스트는 `/data/adb`와 `/vendor`에 씁니다. 실패를 재현하고 수정한 뒤 빠른 테스트를 실행하세요. 배포 전 전체 테스트를 실행하고 검증하지 못한 기기 조건을 기록하세요.

<a id="ja"></a>

## 日本語

使い捨ての隔離環境でのみ実行してください。一部のテストは `/data/adb` と `/vendor` に書き込みます。失敗を再現し、修正後に簡易テストを実行します。公開前に全テストを実行し、未検証の端末条件を記録してください。

```sh
sh tests/tdd.sh red tests/cases/example.sh  # replace with your test path
sh tests/tdd.sh quick
sh tests/tdd.sh full
```
