local M = {}
function M.new(code, message, retryable)
    return {code = code, message = message or code, retryable = retryable == true}
end
return M
