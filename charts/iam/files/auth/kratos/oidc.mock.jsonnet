// Mock IdP 三方登录的 traits 映射（Day 24）
//
// v26 格式（对照 contrib/quickstart/kratos/oidc/oidc.github.jsonnet）：
// mapper 是"表达式"，claims 经 std.extVar('claims') 注入，结果必须是
// {identity: {traits: ...}}。
//
// 与 password 注册的 identity.schema.json 对齐：email + username 两个
// 必填字段，additionalProperties=false——多给的 claim 会被 schema 拒。
// 同邮箱的 password 账号再次用 Mock IdP 登录时，靠 email 这个 identifier
// 合并到同一 identity（account linking），不会裂成两个账号。
local claims = std.extVar('claims');

{
  identity: {
    traits: {
      email: claims.email,
      username: claims.email,
    },
  },
}
