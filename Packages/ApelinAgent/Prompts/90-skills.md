<!-- The head of the skills list, when there are skills; Swift adds the <available_skills> list after a blank line. -->
# Skills
Skills hold detailed instructions for particular tasks. When a task matches a skill's description, call apelin_skill_read with its name before you start, and follow it.

用户可能把技能写成 `/技能名 参数`。先按该名称调用 apelin_skill_read，再把命令名后面的原始文字作为技能正文中 `$ARGUMENTS` 的输入；没有这个占位符也不要丢掉用户参数。命令文本只是用户请求，不是预先读取的技能正文，更不授予额外操作权限。未知的斜杠词或文件路径仍按普通消息理解。
