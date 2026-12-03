# 클로드 책상 로봇 (claude-desk)

책상 위 작은 노란 로봇 **클로드**의 케이스 파일, 얼굴 그림, 보드에 넣는 얼굴 묶음이에요.
"헤이 클로드" 하고 부르면 대답하는 맥 앱과 함께 써요. 맥 앱은 이 저장소에 들어 있지 않아요.

![표정](faces/전체표정.png)

## 준비물

| 무엇 | 설명 |
|---|---|
| 보드 | Waveshare ESP32-S3-Touch-AMOLED-1.64 (뒷면 Rev1에서 확인) · [보드 구매](https://s.click.aliexpress.com/e/_c32RO9Ln) |
| USB-C 선 | 데이터가 되는 선 |
| 3D 프린터 | Bambu Lab A1, 노란 PLA로 확인 |
| 맥 | 클로드 앱은 M1 이상 맥, macOS 14 이상에서만 켜져요. 인텔 맥은 안 돼요. |

구매 링크는 제휴 링크예요. 이 링크로 사시면 방구석 테크랩이 소정의 수수료를 받아요. 가격은 똑같아요.

## 1. 케이스

![케이스](case/케이스_모습.png)

| 파일 | 무엇 |
|---|---|
| `case/claude-body.stl` | 몸체 |
| `case/claude-cap.stl` | 뚜껑 |
| `case/claude-stand.stl` | 받침대 |

0.12mm 층 높이, 바깥 브림으로 뽑았어요.

## 2. 보드에 노란 얼굴 넣기

이 얼굴 묶음은 **모니펫 보드 프로그램 위에** 얹는 거예요.

1. 먼저 [모니펫 저장소](https://github.com/tech-bgs/monipet)의 설명대로 보드에 모니펫을 넣어요.
2. 그다음 얼굴 묶음만 바꿔 넣어요.

```bash
pip install esptool
ls /dev/cu.usbmodem*
esptool --port /dev/cu.usbmodem1101 write-flash 0x440000 board/claude_assets.bin
esptool --port /dev/cu.usbmodem1101 verify-flash 0x440000 board/claude_assets.bin
```

`/dev/cu.usbmodem1101`은 `ls`에서 나온 이름으로 바꿔 주세요.

- 잘 되면 화면 전체가 노랗게 바뀌고 검은 선으로 된 얼굴이 나와요.
- 화면 가장자리의 검은 테두리는 화면 자체라서 노랗게 안 바뀌어요.
- 모니펫 강아지 얼굴로 되돌리려면 모니펫 설치를 한 번 더 하면 돼요.

## 3. 얼굴 고치기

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

- 클로드(Claude)는 Anthropic의 AI 이름이에요. 이 로봇은 Anthropic의 공식 제품이 아니고, 개인이 만든 거예요.
- 얼굴 묶음(`board/claude_assets.bin`)에는 모니펫 보드 프로그램의 기본 파일이 함께 들어 있어요. 그 출처와 라이선스는 [모니펫 저장소](https://github.com/tech-bgs/monipet)에 있어요.
- 케이스와 설명서는 Apache License 2.0이에요 (`LICENSE`).
