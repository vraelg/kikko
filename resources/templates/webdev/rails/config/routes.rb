Rails.application.routes.draw do
  get "/healthz", to: proc { [ 200, { "content-type" => "text/plain" }, [ "ok" ] ] }

  resources :notes, only: %i[index create destroy]
  root "notes#index"
end
