# Model Icons Attribution

All vendor SVG icons in `Resources/icons/` are sourced from **LobeHub Icons** (`lobehub/lobe-icons`), licensed under the **MIT License**:

- Repository: `https://github.com/lobehub/lobe-icons`
- License: MIT License (`https://github.com/lobehub/lobe-icons/blob/master/LICENSE`)

| Local File | Upstream Path in `lobehub/lobe-icons` | Mode | Status |
| --- | --- | --- | --- |
| `claude.svg` | `packages/static-svg/icons/claude-color.svg` | Color | Official |
| `gemini.svg` | `packages/static-svg/icons/gemini-color.svg` | Color | Official |
| `openai.svg` | `packages/static-svg/icons/openai.svg` | Monochrome (`template`) | Official |
| `copilot.svg` | `packages/static-svg/icons/githubcopilot.svg` | Monochrome (`template`) | Official |
| `deepseek.svg` | `packages/static-svg/icons/deepseek-color.svg` | Color | Official（11/22 由副把手從 upstream master 9752d96749 取得；僅把 1em 尺寸改成 24、currentColor 改成 #000000，與其他圖示一致） |
| `qwen.svg` | `packages/static-svg/icons/qwen-color.svg` | Color | Official（11/22 由副把手從 upstream master 9752d96749 取得；僅把 1em 尺寸改成 24、currentColor 改成 #000000，與其他圖示一致） |
| `groq.svg` | `packages/static-svg/icons/groq.svg` | Monochrome (`template`) | Official（11/22 由副把手從 upstream master 9752d96749 取得；僅把 1em 尺寸改成 24、currentColor 改成 #000000，與其他圖示一致） |
| `muse.svg` | **不是 LobeHub**：muse.ai 官網宣告的網站圖示 `https://muse.ai/images/favicon/app-squiggle.svg`（Meta 商標） | Color（藍色漸層） | 12/12 放入提供的檔案；只把 width／height 改成 24、補 `<title>Muse</title>`，viewBox 維持 0 0 100 100，路徑與漸層原樣。**只放在私人版，同步公版時不要帶這個檔，也不要在公版程式裡引用它。** |
