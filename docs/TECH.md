# 架构 · Architecture · 구조 · 構成

[简体中文](#zh) · [English](#en) · [한국어](#ko) · [日本語](#ja)

<a id="zh"></a>

## 简体中文

启动脚本加载配置，守护进程定期读取状态。面板通过两个命令分别读取实时功率和完整状态。采样只加载必要函数；平滑值取最近 60 秒内同一充电状态的最多五个样本，不足三个时返回本次值。

<a id="en"></a>

## English

Boot scripts load configuration and the daemon polls device state. The panel requests power and full status separately. The power path loads only its dependencies. Smoothing uses up to five samples in the same charging group over 60 seconds; fewer than three returns the current value.

<a id="ko"></a>

## 한국어

부팅 스크립트가 설정을 불러오고 데몬이 상태를 주기적으로 확인합니다. 패널은 전력과 전체 상태를 별도로 요청합니다. 전력 측정에는 필요한 함수만 불러옵니다. 최근 60초 동안 같은 충전 상태의 표본을 최대 5개 사용하며 3개 미만이면 현재 값을 반환합니다.

<a id="ja"></a>

## 日本語

起動スクリプトが設定を読み込み、デーモンが定期的に状態を確認します。パネルは電力と全体の状態を別々に取得します。電力測定では必要な関数だけを読み込みます。直近 60 秒間の同じ充電状態のサンプルを最大 5 件使い、3 件未満なら今回の値を返します。

`post-fs-data.sh` → `service.sh` · `webroot/index.html` → `action.sh power` / `action.sh json` · `lib/power.sh` · `/data/adb/quickcharge/state.conf`
