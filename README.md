# 클짱이 (Klzzangi)

책상 위 작은 노란 로봇 **클짱이**의 맥 앱 코드, 케이스 파일, 얼굴 그림, 보드에 넣는 얼굴 묶음이에요.
이름을 부르면 Claude가 대답해요.

**만드는 순서는 [클짱이 시작하기](https://tech-bgs.github.io/klzzangi/start/) 페이지에 있어요.** 그 페이지대로 하면 돼요.

![표정](faces/전체표정.png)

## 최신 소식

- **0.8.0 (12월 한정):** "크리스마스 캐럴 불러봐"라고 하면 노래를 불러요. 이미 설치했으면 앱에 뜨는 "새 버전이 있어요"에서 업데이트하면 돼요.

## 만드는 데 필요한 것

| 무엇 | 설명 |
|---|---|
| 보드 | Waveshare ESP32-S3-Touch-AMOLED-1.64 · [보드 구매](https://s.click.aliexpress.com/e/_c32RO9Ln) |
| USB-C 선 | 데이터가 되는 선 |
| 케이스 | 아래 파일로 직접 뽑거나, [시작하기](https://tech-bgs.github.io/klzzangi/start/)에서 사요 |
| 클짱이 설치 | 9,900원, 보드 1대에 한 번. 보드 설치와 맥 앱에 주문번호를 넣어요 |
| 맥 | M1 이상 맥, macOS 14 이상. 인텔 맥은 안 돼요 |
| Claude 키 | 대화 값은 쓴 만큼 Anthropic에 직접 내요 |

구매 링크는 제휴 링크예요. 이 링크로 사시면 방구석 테크랩이 소정의 수수료를 받아요. 가격은 똑같아요.

## 케이스 직접 뽑기

![케이스](case/케이스_모습.png)

| 파일 | 무엇 |
|---|---|
| `case/claude-body.stl` | 몸체 |
| `case/claude-cap.stl` | 뚜껑 |
| `case/claude-stand.stl` | 받침대 |

Bambu Lab A1, 노란 PLA, 0.12mm 층 높이, 바깥 브림으로 뽑았어요.

## 맥 앱 직접 만들기

맥 앱 코드는 `app/` 에 있어요. 직접 만든 앱은 주문번호 없이 써요.

```bash
xcode-select --install   # 처음 한 번
cd app
./build-app.sh
open build/클짱이.app
```

- M1 이상 맥, macOS 14 이상이 필요해요.
- 받아 적기(whisper.cpp)와 무료 AI 엔진(llama.cpp)은 저장소에 없어요. [릴리스](https://github.com/tech-bgs/klzzangi/releases/latest)의 앱을 `/Applications`에 먼저 깔아 두면 거기서 복사해요.
- Claude 키는 직접 만들어 넣어요. 방법은 [시작하기](https://tech-bgs.github.io/klzzangi/start/) 4번에 있어요.

### 보드 직접 넣기

1. [모니펫 저장소](https://github.com/tech-bgs/monipet)의 설명대로 보드에 모니펫을 넣어요.
2. 그다음 노란 얼굴 묶음만 바꿔 넣어요.

```bash
pip install esptool
ls /dev/cu.usbmodem*
esptool --port /dev/cu.usbmodem1101 write-flash 0x440000 board/claude_assets.bin
esptool --port /dev/cu.usbmodem1101 verify-flash 0x440000 board/claude_assets.bin
```

`/dev/cu.usbmodem1101`은 `ls`에서 나온 이름으로 바꿔 주세요. 잘 되면 화면 전체가 노랗게 바뀌고 검은 선으로 된 얼굴이 나와요.

## 얼굴 고치기

`faces/make_faces_claude.py`가 얼굴 23개를 그려요. 결과는 `faces/gif/`에 나와요.

지금 앱이 보드에 보여 달라고 하는 얼굴은 5가지예요: 평소, 듣는 중, 생각 중, 말하는 중, 잠자기. 나머지 얼굴은 보드에 들어 있지만 아직 나오지 않아요.

```bash
cd faces
pip install pillow
python3 make_faces_claude.py
```

- 화면 자국(번인)을 줄이려고 얼굴이 몇 픽셀씩 천천히 움직이고, 눈을 깜빡이고, 잠잘 때는 어두운 노랑을 써요.
- 보드에 넣으려면 GIF를 얼굴 묶음(SPIFFS)으로 다시 만들어야 해요. 그 방법은 아직 이 저장소에 없어요.

## 알려 둘 것

- Claude는 Anthropic의 AI 이름이에요. 클짱이는 Anthropic의 공식 제품이 아니고, 개인이 만든 거예요.
- 얼굴 묶음(`board/claude_assets.bin`)에는 모니펫 보드 프로그램의 기본 파일이 함께 들어 있어요. 그 출처와 라이선스는 [모니펫 저장소](https://github.com/tech-bgs/monipet)에 있어요.
- 케이스와 설명서는 Apache License 2.0이에요. 얼굴 그림은 클짱이 얼굴이라고 밝히면 써도 돼요. 자세한 건 `LICENSE`에 있어요.
