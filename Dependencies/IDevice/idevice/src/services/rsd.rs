//! Remote Service Discovery
//! Communicates via XPC and returns advertised services

use std::collections::HashMap;

use serde::Deserialize;
use tracing::{debug, warn};

use crate::{IdeviceError, ReadWrite, RemoteXpcClient, provider::RsdProvider};

/// Describes an available XPC service
#[derive(Debug, Clone, Deserialize)]
pub struct RsdService {
    /// Required entitlement to access this service
    pub entitlement: String,
    /// Port number where the service is available
    pub port: u16,
    /// Whether the service uses remote XPC
    pub uses_remote_xpc: bool,
    /// Optional list of supported features
    pub features: Option<Vec<String>>,
    /// Optional service version number
    pub service_version: Option<i64>,
}

#[derive(Debug, Clone)]
pub struct RsdHandshake {
    pub services: HashMap<String, RsdService>,
    pub protocol_version: usize,
    pub properties: HashMap<String, plist::Value>,
    pub uuid: String,
}

impl RsdHandshake {
    pub async fn new(socket: impl ReadWrite) -> Result<Self, IdeviceError> {
        let mut xpc_client = RemoteXpcClient::new(socket).await?;
        xpc_client.do_handshake().await?;
        xpc_client.send_device_handshake().await?;
        Self::from_message(xpc_client.recv_root().await?)
    }

    fn from_message(data: plist::Value) -> Result<Self, IdeviceError> {
        let services_dict = match data
            .as_dictionary()
            .and_then(|x| x.get("Services"))
            .and_then(|x| x.as_dictionary())
        {
            Some(d) => d,
            None => {
                return Err(IdeviceError::UnexpectedResponse(
                    "missing Services dictionary in RSD handshake".into(),
                ));
            }
        };

        if services_dict.len() > 1024 {
            return Err(IdeviceError::UnexpectedResponse(
                "too many RSD services".into(),
            ));
        }

        // Parse available services
        let mut services: HashMap<String, RsdService> = HashMap::new();
        for (name, service) in services_dict.into_iter() {
            match service.as_dictionary() {
                Some(service) => {
                    let entitlement = match service.get("Entitlement").and_then(|x| x.as_string()) {
                        Some(e) => e.to_string(),
                        None => {
                            warn!("Service did not contain entitlement string");
                            continue;
                        }
                    };
                    let port = match service
                        .get("Port")
                        .and_then(|x| x.as_string())
                        .and_then(|x| x.parse::<u16>().ok())
                        .filter(|port| *port != 0)
                    {
                        Some(e) => e,
                        None => {
                            warn!("Service did not contain a valid port");
                            continue;
                        }
                    };
                    let uses_remote_xpc = match service
                        .get("Properties")
                        .and_then(|x| x.as_dictionary())
                        .and_then(|x| x.get("UsesRemoteXPC"))
                        .and_then(|x| x.as_boolean())
                    {
                        Some(e) => e.to_owned(),
                        None => false, // default is false
                    };

                    let features = service
                        .get("Properties")
                        .and_then(|x| x.as_dictionary())
                        .and_then(|x| x.get("Features"))
                        .and_then(|x| x.as_array())
                        .map(|f| {
                            f.iter()
                                .filter_map(|x| x.as_string())
                                .map(|x| x.to_string())
                                .collect::<Vec<String>>()
                        });

                    let service_version = service
                        .get("Properties")
                        .and_then(|x| x.as_dictionary())
                        .and_then(|x| x.get("ServiceVersion"))
                        .and_then(|x| x.as_signed_integer())
                        .map(|e| e.to_owned());

                    services.insert(
                        name.to_string(),
                        RsdService {
                            entitlement,
                            port,
                            uses_remote_xpc,
                            features,
                            service_version,
                        },
                    );
                }
                None => {
                    warn!("Service is not a dictionary!");
                    continue;
                }
            }
        }

        let protocol_version = match data.as_dictionary().and_then(|x| {
            x.get("MessagingProtocolVersion")
                .and_then(|x| x.as_signed_integer())
                .and_then(|version| usize::try_from(version).ok())
        }) {
            Some(p) => p,
            None => {
                return Err(IdeviceError::UnexpectedResponse(
                    "invalid MessagingProtocolVersion in RSD handshake".into(),
                ));
            }
        };

        let uuid = match data
            .as_dictionary()
            .and_then(|x| x.get("UUID").and_then(|x| x.as_string()))
        {
            Some(u) => u.to_string(),
            None => {
                return Err(IdeviceError::UnexpectedResponse(
                    "missing UUID in RSD handshake".into(),
                ));
            }
        };

        let properties = match data
            .as_dictionary()
            .and_then(|x| x.get("Properties").and_then(|x| x.as_dictionary()))
        {
            Some(d) => d
                .into_iter()
                .map(|(name, prop)| (name.to_owned(), prop.to_owned()))
                .collect::<HashMap<String, plist::Value>>(),
            None => {
                return Err(IdeviceError::UnexpectedResponse(
                    "missing Properties dictionary in RSD handshake".into(),
                ));
            }
        };

        Ok(Self {
            services,
            protocol_version,
            properties,
            uuid,
        })
    }

    pub async fn connect<T>(&mut self, provider: &mut impl RsdProvider) -> Result<T, IdeviceError>
    where
        T: crate::RsdService,
    {
        let service_name = T::rsd_service_name();
        let service = match self.services.get(&service_name.to_string()) {
            Some(s) => s,
            None => {
                return Err(IdeviceError::ServiceNotFound);
            }
        };

        debug!(
            "Connecting to RSD service {service_name} on port {}",
            service.port
        );
        let stream = provider.connect_to_service_port(service.port).await?;
        T::from_stream(stream).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(version: i64) -> plist::Value {
        plist_macro::plist!({
            "Services": {
                "accepted":{"Port":"65535","Entitlement":"fixture"},
                "absent":{"Entitlement":"fixture"},
                "zero":{"Port":"0","Entitlement":"fixture"},
                "outOfRange":{"Port":"65536","Entitlement":"fixture"}
            },
            "UUID":"fixture",
            "MessagingProtocolVersion":version,
            "Properties":{}
        })
    }

    #[test]
    fn t07_only_serves_valid_observed_endpoints() {
        let value = RsdHandshake::from_message(record(1)).unwrap();
        assert_eq!(value.services["accepted"].port, 65535);
        assert_eq!(value.services.len(), 1);
    }

    #[test]
    fn t07_service_map_is_bounded_even_for_unavailable_services() {
        let mut message = record(1);
        let services = message
            .as_dictionary_mut()
            .unwrap()
            .get_mut("Services")
            .unwrap()
            .as_dictionary_mut()
            .unwrap();
        for i in services.len()..1024 {
            services.insert(i.to_string(), plist::Value::Dictionary(Default::default()));
        }
        let mut extra = message.clone();
        extra
            .as_dictionary_mut()
            .unwrap()
            .get_mut("Services")
            .unwrap()
            .as_dictionary_mut()
            .unwrap()
            .insert("extra".into(), false.into());
        assert!(RsdHandshake::from_message(message).is_ok());
        assert!(RsdHandshake::from_message(extra).is_err());
    }

    #[test]
    fn t07_negative_protocol_version_is_rejected() {
        assert!(RsdHandshake::from_message(record(-1)).is_err());
    }
}
