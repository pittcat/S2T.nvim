import anthropic
import os

# 设置MiniMax API配置
os.environ["ANTHROPIC_BASE_URL"] = "https://api.minimaxi.com/anthropic"
os.environ["ANTHROPIC_API_KEY"] = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJHcm91cE5hbWUiOiJwaXR0Y2F0IGluZGllIiwiVXNlck5hbWUiOiJwaXR0Y2F0IGluZGllIiwiQWNjb3VudCI6IiIsIlN1YmplY3RJRCI6IjE5OTQzOTYyOTU1MTg3NTc0OTciLCJQaG9uZSI6IjEzMzQwMjQ0OTg2IiwiR3JvdXBJRCI6IjE5OTQzOTYyOTU1MTAzNjg4ODkiLCJQYWdlTmFtZSI6IiIsIk1haWwiOiIiLCJDcmVhdGVUaW1lIjoiMjAyNS0xMS0zMCAxNjoxNTozMyIsIlRva2VuVHlwZSI6NCwiaXNzIjoibWluaW1heCJ9.CWfh7XZmI1zI4_Gl4zFc3in_xK92BiUx33xjUAKf1TL8l7JYREHe7IGiJJ_4mkJcfqj6cxulWpyCSFR7biGKnx0g5NfqCWYpBR46usHZHecST7JrGB_5qltuxLduBhxYmGW-4t2QaT3DzXf7nM-vTR6q0gB1-YZqMQ7T5jrkZDbjdrKiClOcKar5gHL4Z5ZDAbeF5k2KGNh6N01iOzuEanqLDwq9EnF9ljEa-wLGg48Nuh8aAXnrVygefOzLLeuqTIV4EmP0jzQDjzOww0UTvfLM9FWaI0BJMSOuIPtoLN84RL2KorX3LV8YDjxwlcQ-cgsRowdFgTeCn18SmTvWRQ"

client = anthropic.Anthropic()

message = client.messages.create(
    model="MiniMax-M2",
    max_tokens=1000,
    system="You are a helpful assistant.",
    messages=[
        {
            "role": "user",
            "content": [
                {
                    "type": "text",
                    "text": "Hi, how are you?"
                }
            ]
        }
    ]
)

for block in message.content:
    if block.type == "thinking":
        print(f"Thinking:\n{block.thinking}\n")
    elif block.type == "text":
        print(f"Text:\n{block.text}\n")
