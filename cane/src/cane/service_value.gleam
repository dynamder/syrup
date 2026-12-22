/// 服务值：`ServiceKey` 对应的值；论文 𝒱_k 的 opaque newtype（`≃_k` 退化为相等）。
pub opaque type ServiceValue {
  ServiceValue(String)
}

/// 构造服务值；任意字符串都合法（包括空串）。
pub fn new(raw: String) -> ServiceValue {
  ServiceValue(raw)
}

/// 取回原始字符串。
pub fn to_string(value: ServiceValue) -> String {
  case value {
    ServiceValue(raw) -> raw
  }
}
