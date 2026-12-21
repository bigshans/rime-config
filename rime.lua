-- translator [[
date_translator = require("date")
time_translator = require("time")
week_translator = require("week")
-- ]]

-- filter [[
-- 过滤含 CJK 扩展的汉字候选项
local charset = require("charset")
charset_filter = charset.filter
charset_comment_filter = charset.comment_filter
single_char_filter = require("single_char")
balance_candidate_filter = require("balance_candidate")
secondary_code_filter = require("secondary_code")
local emoji = require("emoji_filter")
emoji_filter = emoji.filter
emoji_translator = emoji.translator
remove_duplicate_filter = require("remove_duplicate")
w2c_filter = require("w2c")
drop_duplicate_filter = require("drop_duplicate")
dynamic_freq_filter = require("dynamic_freq")
simplified_clean_filter = require("simplified_clean")
-- ]]

-- processor [[
prediction_guard_processor = require("prediction_guard")
local personal_predict = require("personal_predict")
personal_predict_processor = personal_predict.processor
personal_predict_translator = personal_predict.translator
personal_predict_filter = personal_predict.context_filter
local user_phrase = require("user_phrase")
user_phrase_processor = user_phrase.processor
user_phrase_translator = user_phrase.translator
local symbol_hint = require("symbol_hint")
symbol_hint_processor = symbol_hint.processor
symbol_hint_translator = symbol_hint.translator
-- ]]

local english = require("english")

english_segmentor = english.Segment
english_translator = english.Translator
english_filter = english.Filter
english_limit = english.Translator2
