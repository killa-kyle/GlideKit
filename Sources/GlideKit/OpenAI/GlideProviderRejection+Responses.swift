#if SWIFT_PACKAGE
import GlideToolLoop
#endif
import Foundation

extension GlideProviderRejection {
    public static func classify(_ type:String,_ event:[String:Any]) -> Self {
        if type == "response.refusal.done" {return .refused}
        let response = event["response"] as? [String:Any]
        let failure = (event["error"] ?? response?["error"]) as? [String:Any]
        let code = failure?["code"] as? String ?? failure?["type"] as? String
        let status = event["status"] as? Int
        switch code {
        case "subscription_sharing_usage_limit_exceeded":return .planUsageLimit
        case "usage_limit_reached","rate_limit_exceeded","insufficient_quota","rate_limit_error":return .limit
        case "invalid_api_key","invalid_token","authentication_error","permission_denied":return .access
        case "server_error","overloaded_error","service_unavailable":return .unavailable
        case "invalid_request_error","invalid_request","invalid_json_schema":return .invalidRequest
        default:
            if status == 429 {return .limit}
            if status == 401 || status == 403 {return .access}
            if let status, (500...599).contains(status) {return .unavailable}
            return type == "response.incomplete" ? .incomplete : .failed
        }
    }
}
