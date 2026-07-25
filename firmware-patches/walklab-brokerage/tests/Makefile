# Host unit tests for WalkLabTransport (O1) + GamepadPilot (H1+H2) pure logic
# + BrokerageActions (단일동작 결정 로직).
# 로봇 toolchain·Robot:: 프레임워크 불요 — pure 로직만 빌드/실행.
# C++03 으로 빌드해 로봇 g++ 호환 가정을 호스트에서도 강제한다.
#
#   make            # build + run (전부)
#   make build      # build only
#   make clean

CXX      ?= c++
CXXFLAGS ?= -std=c++03 -Wall -Wextra -O0 -g -pthread
SRC       = ../WalkLabTransport.cpp test_transport.cpp
BIN       = test_transport
GP_SRC    = ../WalkLabTransport.cpp ../GamepadPilot.cpp test_gamepad.cpp
GP_BIN    = test_gamepad
BA_SRC    = ../WalkLabTransport.cpp ../GamepadPilot.cpp test_brokerage_actions.cpp
BA_BIN    = test_brokerage_actions
# 음성 큐 + MODE 버튼 순수 로직 (2026-07-25). AudioCue.cpp 는 POSIX 만 쓰므로 호스트 빌드 가능.
AM_SRC    = ../AudioCue.cpp ../WalkLabTransport.cpp ../GamepadPilot.cpp test_audio_mode.cpp
AM_BIN    = test_audio_mode

.PHONY: all build run clean
all: run

build: $(BIN) $(GP_BIN) $(BA_BIN) $(AM_BIN)

$(BIN): $(SRC) ../WalkLabTransport.h
	$(CXX) $(CXXFLAGS) -o $(BIN) $(SRC)

$(GP_BIN): $(GP_SRC) ../WalkLabTransport.h ../GamepadPilot.h
	$(CXX) $(CXXFLAGS) -o $(GP_BIN) $(GP_SRC)

$(BA_BIN): $(BA_SRC) ../BrokerageActions.h ../GamepadPilot.h ../WalkLabTransport.h
	$(CXX) $(CXXFLAGS) -o $(BA_BIN) $(BA_SRC)

$(AM_BIN): $(AM_SRC) ../AudioCue.h ../ModeButton.h ../BrokerageActions.h
	$(CXX) $(CXXFLAGS) -o $(AM_BIN) $(AM_SRC)

run: $(BIN) $(GP_BIN) $(BA_BIN) $(AM_BIN)
	./$(BIN)
	./$(GP_BIN)
	./$(BA_BIN)
	./$(AM_BIN)

clean:
	rm -f $(BIN) $(GP_BIN) $(BA_BIN) $(AM_BIN)
